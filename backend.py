"""USB-only iPhone location worker. One JSON command per line on stdin.

Only `set` and `clear` change location. Disconnect/reconnect never replays a set.
stdout is JSON; diagnostics go to stderr. All tool caches stay in this project.
"""
import asyncio
import json
import logging
import math
import os
import sys
from contextlib import AsyncExitStack
from pathlib import Path
from random import random

import pymobiledevice3.common as pmd_common
from geographiclib.geodesic import Geodesic

STATE = Path(os.environ.get("IPHONE_LOCATION_STATE_DIR", Path(__file__).parent / ".state"))
STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
pmd_common._HOMEFOLDER = STATE  # pymobiledevice3 11.50.3 has no macOS cache-path option.

from pymobiledevice3.exceptions import PyMobileDevice3Exception
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.remote.userspace_tunnel import UserspaceRsdTunnel
from pymobiledevice3.services.dvt.instruments.device_info import DeviceInfo
from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
from pymobiledevice3.services.dvt.instruments.location_simulation import LocationSimulation
from pymobiledevice3.usbmux import list_devices

log = logging.getLogger("location-tool")
USB_LOOKUP_TIMEOUT = 8


class UserError(Exception):
    pass


def emit(event, **fields):
    print(json.dumps({"event": event, **fields}, ensure_ascii=False), flush=True)


def coordinates(command):
    try:
        lat, lon = float(command["latitude"]), float(command["longitude"])
    except (KeyError, TypeError, ValueError):
        raise UserError("请输入有效的纬度和经度。") from None
    if not math.isfinite(lat) or not math.isfinite(lon) or not -90 <= lat <= 90 or not -180 <= lon <= 180:
        raise UserError("纬度范围是 -90 至 90，经度范围是 -180 至 180。")
    return lat, lon


def location_for_set(command):
    lat, lon = coordinates(command)
    radius = command.get("radius_m", 0)
    if type(radius) not in (int, float) or not 0 <= radius <= 10_000:
        raise UserError("随机偏移半径应在 0 至 10000 米之间。")
    if radius == 0:
        return lat, lon, 0

    # Area grows with distance squared. A uniform distance would favor the center.
    distance = radius * math.sqrt(random())
    bearing = 360 * random()
    point = Geodesic.WGS84.Direct(lat, lon, bearing, distance)
    return point["lat2"], point["lon2"], distance


async def usb_ids():
    async with asyncio.timeout(USB_LOOKUP_TIMEOUT):
        return sorted(device.serial for device in await list_devices() if device.is_usb)


async def phone_info(serial):
    async with await create_using_usbmux(
        serial=serial, connection_type="USB", autopair=False,
        pairing_records_cache_folder=STATE,
    ) as device:
        if not device.paired:
            raise UserError("请解锁 iPhone，并在访达中确认信任这台 Mac。")
        enabled = await device.get_developer_mode_status()
        return {"id": serial, "name": device.all_values.get("DeviceName") or device.display_name or "iPhone",
                "version": device.product_version, "ready": enabled,
                "detail": "开发者模式已开启" if enabled else "请先开启开发者模式"}


class Session:
    def __init__(self, serial):
        self.serial = serial
        self.stack = AsyncExitStack()
        self.tunnel = None
        self.location = None
        self.info = None

    @property
    def connected(self):
        return self.tunnel is not None and self.tunnel.rsd is not None

    async def open(self):
        try:
            info = await phone_info(self.serial)
            if not info["ready"]:
                raise UserError("请在 iPhone 上开启开发者模式，并完成重启后的确认。")
            self.tunnel = UserspaceRsdTunnel(serial=self.serial, autopair=False, remotepairing_fallback=False)
            rsd = await self.stack.enter_async_context(self.tunnel)
            dvt = await self.stack.enter_async_context(DvtProvider(rsd))
            self.location = await self.stack.enter_async_context(LocationSimulation(dvt))
            self.info = await self.stack.enter_async_context(DeviceInfo(dvt))
            return self
        except BaseException:
            await self.close()
            raise

    async def set(self, lat, lon):
        await self.location.set(lat, lon)

    async def clear(self):
        await self.location.clear()
        # clear is one-way. A subsequent reply on this transport confirms it is still
        # alive; it does NOT claim to measure the phone's real GPS position.
        await self.info.mach_time_info()

    async def close(self):
        await self.stack.aclose()


class Controller:
    def __init__(self, factory=Session):
        self.factory = factory
        self.session = None

    async def release(self):
        session, self.session = self.session, None
        if session is not None:
            try:
                async with asyncio.timeout(10):
                    await session.close()
            except (PyMobileDevice3Exception, OSError, TimeoutError):
                log.warning("Device connection ended before transport cleanup completed.")
            except Exception:
                log.exception("Unexpected transport cleanup failure.")

    async def connect(self, serial):
        if self.session is not None:
            if self.session.connected:
                if self.session.serial != serial:
                    raise UserError("请先恢复当前设备的定位，再切换设备。")
                return self.session
            await self.release()
        session = self.factory(serial)
        async with asyncio.timeout(45):
            await session.open()
        self.session = session
        return session

    async def set(self, serial, lat, lon):
        session = await self.connect(serial)
        async with asyncio.timeout(20):
            await session.set(lat, lon)

    async def clear(self, serial):
        # Fresh connection is intentional: recovery must not require a prior SET.
        session = await self.connect(serial)
        try:
            async with asyncio.timeout(20):
                await session.clear()
        finally:
            await self.release()


class Worker:
    def __init__(self):
        self.controller = Controller()
        self.lock = asyncio.Lock()
        self.device_cache = None
        self.scan_error = None

    async def scan(self, force=False):
        try:
            async with asyncio.timeout(30):
                # A connection_error clears the UI, even when the same IDs return.
                await self._scan(force or self.scan_error is not None)
            self.scan_error = None
        except (OSError, PyMobileDevice3Exception, TimeoutError) as error:
            if self.scan_error != type(error).__name__:
                self.scan_error = type(error).__name__
                log.warning("USB discovery unavailable: %s", error)
                emit("connection_error", message="暂时无法访问 USB 服务，正在自动重试。")
        except Exception as error:
            self.scan_error = type(error).__name__
            log.exception("Device discovery failed unexpectedly.")
            emit("connection_error", message="读取设备状态失败，正在自动重试。详情请查看日志。")

    async def _scan(self, force):
        ids = await usb_ids()
        session = self.controller.session
        if session and (session.serial not in ids or not session.connected):
            serial = session.serial
            await self.controller.release()
            log.warning("USB location session disconnected; phone location is unverified.")
            emit("disconnected", device_id=serial,
                 message="连接已断开，手机定位状态未知。重新连接后可手动恢复。")
        # A phone can reappear on USB before it is ready. Reuse only ready devices.
        previous = self.device_cache
        unchanged = not force and previous is not None and list(previous) == ids
        cache = {}
        for serial in ids:
            info = previous[serial] if unchanged else None
            if info is None or not info["ready"]:
                try:
                    async with asyncio.timeout(8):
                        info = await phone_info(serial)
                except (UserError, PyMobileDevice3Exception, OSError, TimeoutError) as error:
                    detail = str(error) if isinstance(error, UserError) else "请解锁手机，正在自动重试"
                    if info is None or info.get("detail") != detail:
                        log.warning("Cannot read attached phone details: %s", type(error).__name__)
                    info = {"id": serial, "name": "iPhone", "version": "", "ready": False,
                            "detail": detail}
            cache[serial] = info
        if not unchanged or cache != previous:
            emit("devices", devices=list(cache.values()))
        self.device_cache = cache

    async def monitor(self):
        while True:
            async with self.lock:
                await self.scan()
            await asyncio.sleep(3)

    async def command(self, command):
        async with self.lock:
            return await self._command(command)

    async def _command(self, command):
        action = command.get("action")
        try:
            if action == "refresh":
                await self.scan(force=True)
            elif action in ("set", "clear"):
                serial = command.get("device_id")
                if not isinstance(serial, str) or not serial:
                    raise UserError("请先选择一台通过 USB 连接的 iPhone。")
                if serial not in await usb_ids():
                    raise UserError("这台 iPhone 尚未连接，请重新插线并解锁。")
                if action == "set":
                    lat, lon, offset = location_for_set(command)
                    await self.controller.set(serial, lat, lon)
                    log.info("Device accepted the requested coordinates.")
                    emit("active", device_id=serial, latitude=lat, longitude=lon, offset_m=offset)
                else:
                    await self.controller.clear(serial)
                    log.info("Stop-location command sent and transport checked.")
                    emit("cleared", device_id=serial,
                         message="已请求停止模拟，请在手机地图确认。若定位不准，先到信号较好的地方重试；持续异常再重启 iPhone。")
            elif action == "quit":
                return False
            else:
                raise UserError("不支持的操作。")
        except UserError as error:
            log.warning("%s rejected: %s", action, error)
            emit("error", action=action, message=str(error))
        except (PyMobileDevice3Exception, OSError, TimeoutError) as error:
            log.warning("%s failed (%s): %s", action, type(error).__name__, error)
            await self.controller.release()
            emit("error", action=action,
                 message="设备操作未完成，定位状态未知。请解锁并重新连接手机后重试；必要时重启手机。")
        except Exception:
            log.exception("Unexpected error during %s.", action)
            await self.controller.release()
            emit("error", action=action, message="操作出现异常，定位状态未知。请重新连接后恢复，并查看日志。")
        finally:
            if action != "quit":
                emit("done", action=action)
        return True

    async def run(self):
        reader = asyncio.StreamReader()
        protocol = asyncio.StreamReaderProtocol(reader)
        await asyncio.get_running_loop().connect_read_pipe(lambda: protocol, sys.stdin)
        monitor = asyncio.create_task(self.monitor())
        emit("ready")
        try:
            while line := await reader.readline():
                try:
                    command = json.loads(line)
                    if not isinstance(command, dict):
                        raise ValueError("Command must be an object")
                except (ValueError, UnicodeDecodeError):
                    log.warning("Rejected malformed input command.")
                    emit("error", message="无法读取操作请求。")
                    emit("done")
                    continue
                if not await self.command(command):
                    break
        finally:
            monitor.cancel()
            await asyncio.gather(monitor, return_exceptions=True)
            # No implicit location changes on disconnect, EOF, or app termination.
            await self.controller.release()


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    try:
        asyncio.run(Worker().run())
    except KeyboardInterrupt:
        log.warning("Worker interrupted; use Restore after reconnecting if needed.")
    except Exception:
        log.exception("Location worker stopped unexpectedly.")
        raise SystemExit(1)
