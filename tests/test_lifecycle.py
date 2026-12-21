import asyncio
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from geographiclib.geodesic import Geodesic

from backend import Controller, UserError, Worker, coordinates, location_for_set


class FakeSession:
    def __init__(self, serial):
        self.serial = serial
        self.connected = True
        self.calls = []
        self.fail_clear = False

    async def open(self):
        self.calls.append("open")

    async def close(self):
        self.calls.append("close")
        self.connected = False

    async def set(self, lat, lon):
        self.calls.append(("set", lat, lon))

    async def clear(self):
        self.calls.append("clear")
        if self.fail_clear:
            raise OSError("USB unplugged while clearing")


class LifecycleTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.sessions = []

        def factory(serial):
            session = FakeSession(serial)
            self.sessions.append(session)
            return session

        self.controller = Controller(factory)

    async def test_each_set_samples_once_from_same_center_and_reports_the_sent_point(self):
        worker = Worker()
        worker.controller = self.controller
        phone = SimpleNamespace(serial="phone-a", is_usb=True)
        command = {"action": "set", "device_id": phone.serial, "latitude": 0, "longitude": 0, "radius_m": 20}
        with patch("backend.list_devices", AsyncMock(return_value=[phone])), patch("backend.emit") as output, \
                patch("backend.random", side_effect=[0.25, 0.25, 0.81, 0.75]):
            for distance, bearing in [(10, 90), (18, -90)]:
                await worker.command(command)
                _, lat, lon = self.sessions[0].calls[-1]
                offset = Geodesic.WGS84.Inverse(0, 0, lat, lon)
                self.assertAlmostEqual(offset["s12"], distance)
                self.assertAlmostEqual(offset["azi1"], bearing)
                output.assert_any_call("active", device_id=phone.serial, latitude=lat, longitude=lon, offset_m=distance)
        self.assertEqual(len(self.sessions[0].calls), 3)  # open, set, set

    async def test_restore_without_any_prior_set_opens_a_new_connection(self):
        await self.controller.clear("phone-a")
        self.assertEqual(self.sessions[0].calls, ["open", "clear", "close"])
        self.assertIsNone(self.controller.session)

    async def test_reconnect_and_restore_never_reapplies_old_coordinates(self):
        await self.controller.set("phone-a", 40.69, -74.04)
        self.sessions[0].connected = False
        await self.controller.clear("phone-a")
        self.assertEqual(self.sessions[1].calls, ["open", "clear", "close"])
        self.assertEqual(self.sessions[1].serial, "phone-a")

    async def test_failed_restore_is_not_reported_as_success(self):
        await self.controller.connect("phone-a")
        self.sessions[0].fail_clear = True
        with self.assertRaises(OSError):
            await self.controller.clear("phone-a")
        self.assertIsNone(self.controller.session)

    async def test_cannot_silently_switch_an_active_phone(self):
        await self.controller.set("phone-a", 40.69, -74.04)
        with self.assertRaises(UserError):
            await self.controller.clear("phone-b")
        self.assertEqual(len(self.sessions), 1)
        self.assertTrue(self.sessions[0].connected)

    async def test_usb_unplug_emits_unknown_and_replug_does_not_set(self):
        worker = Worker()
        worker.controller = self.controller
        await self.controller.set("phone-a", 40.69, -74.04)
        phone = SimpleNamespace(serial="phone-a", is_usb=True)
        with patch("backend.emit") as output, patch("backend.list_devices", AsyncMock(return_value=[])):
            await worker.scan()
            self.assertTrue(any(call.args[0] == "disconnected" for call in output.call_args_list))
            self.assertFalse(any(call.args[0] == "cleared" for call in output.call_args_list))
        with patch("backend.emit"), patch("backend.list_devices", AsyncMock(return_value=[phone])), \
                patch("backend.phone_info", AsyncMock(return_value={"id": "phone-a"})):
            await worker.scan()
        self.assertEqual(len(self.sessions), 1)
        self.assertIsNone(self.controller.session)

    async def test_usb_scan_recovery_republishes_same_phone_without_replaying_location(self):
        worker = Worker()
        worker.controller = self.controller
        phone = SimpleNamespace(serial="phone-a", is_usb=True)
        await self.controller.set(phone.serial, 40.69, -74.04)
        scans = [[phone], OSError("USB unavailable"), OSError("USB unavailable"), [phone], [phone]]
        with (
            patch("backend.list_devices", AsyncMock(side_effect=scans)),
            patch("backend.phone_info", AsyncMock(return_value={"id": phone.serial, "ready": True})),
            patch("backend.emit") as output,
            self.assertLogs("location-tool", level="WARNING") as logs,
        ):
            for _ in scans:
                await worker.scan()
        self.assertEqual([call.args[0] for call in output.call_args_list], ["devices", "connection_error", "devices"])
        output.assert_called_with("devices", devices=[{"id": phone.serial, "ready": True}])
        self.assertEqual(len(logs.records), 1)
        self.assertEqual(self.sessions[0].calls, ["open", ("set", 40.69, -74.04)])

    async def test_retry_only_unresponsive_phone_after_reconnect(self):
        worker = Worker()
        phones = [SimpleNamespace(serial=name, is_usb=True) for name in ("a", "b")]
        a, b = ({"id": phone.serial, "ready": True} for phone in phones)
        with (
            patch("backend.list_devices", AsyncMock(return_value=phones)),
            patch("backend.phone_info", AsyncMock(side_effect=[a, TimeoutError(), TimeoutError(), b])) as info,
            patch("backend.emit") as output,
            self.assertLogs("location-tool", level="WARNING") as logs,
        ):
            for _ in range(4):
                await worker.scan()
        self.assertEqual([call.args[0] for call in info.await_args_list], ["a", "b", "b", "b"])
        self.assertEqual(len(logs.records), 1)
        self.assertEqual(output.call_count, 2)
        self.assertFalse(output.call_args_list[0].kwargs["devices"][1]["ready"])
        output.assert_called_with("devices", devices=[a, b])

    async def test_failed_manual_refresh_recovers_on_next_background_scan(self):
        worker = Worker()
        with (
            patch("backend.list_devices", AsyncMock(side_effect=[[], OSError("USB unavailable"), []])),
            patch("backend.emit") as output,
            self.assertLogs("location-tool", level="WARNING"),
        ):
            await worker.scan()
            await worker.command({"action": "refresh"})
            await worker.scan()
        self.assertEqual([call.args[0] for call in output.call_args_list],
                         ["devices", "connection_error", "done", "devices"])
        output.assert_called_with("devices", devices=[])

    async def test_reconnected_phone_becomes_ready_without_another_id_change(self):
        worker = Worker()
        phone = SimpleNamespace(serial="a", is_usb=True)
        ready = {"id": "a", "ready": True}
        waiting = {"id": "a", "ready": False, "detail": "请先开启开发者模式"}
        with (
            patch("backend.list_devices", AsyncMock(side_effect=[[phone], [], [phone], [phone], [phone]])),
            patch("backend.phone_info", AsyncMock(side_effect=[ready, waiting, ready])),
            patch("backend.emit") as output,
        ):
            for _ in range(5):
                await worker.scan()
        self.assertEqual([call.kwargs["devices"] for call in output.call_args_list],
                         [[ready], [], [waiting], [ready]])

    async def test_hung_usb_lookup_releases_command_lock_without_sending_location(self):
        worker = Worker()
        worker.controller = self.controller
        for action in ("set", "clear"):
            with (
                self.subTest(action=action),
                patch("backend.USB_LOOKUP_TIMEOUT", 0.01),
                patch("backend.list_devices", asyncio.Event().wait),
                patch("backend.emit") as output,
                self.assertLogs("location-tool", level="WARNING"),
            ):
                async with asyncio.timeout(1):
                    await worker.command({"action": action, "device_id": "a", "latitude": 1, "longitude": 2})
                self.assertEqual([call.args[0] for call in output.call_args_list], ["error", "done"])
                self.assertFalse(worker.lock.locked())
                self.assertEqual(self.sessions, [])


class CoordinateTests(unittest.TestCase):
    def test_missing_or_zero_radius_preserves_exact_coordinates(self):
        command = {"latitude": -42.123456789, "longitude": 180}
        with patch("backend.random") as sample:
            for request in (command, dict(command, radius_m=0)):
                self.assertEqual(location_for_set(request), (-42.123456789, 180, 0))
            sample.assert_not_called()

    def test_invalid_radii_are_rejected(self):
        for radius in [-1, 10_001, float("inf"), float("nan"), True, None, "20"]:
            with self.subTest(radius=radius), self.assertRaises(UserError):
                location_for_set({"latitude": 0, "longitude": 0, "radius_m": radius})

    def test_offsets_stay_in_range_at_poles_and_across_date_line(self):
        for lat, lon in [(90, 0), (-90, 180), (89.99999, -179.99999), (0, 179.99999)]:
            with self.subTest(lat=lat, lon=lon), patch("backend.random", side_effect=[0.999999, 0.25]):
                new_lat, new_lon, distance = location_for_set({"latitude": lat, "longitude": lon, "radius_m": 20})
                self.assertTrue(-90 <= new_lat <= 90 and -180 <= new_lon <= 180)
                actual = Geodesic.WGS84.Inverse(lat, lon, new_lat, new_lon)["s12"]
                self.assertAlmostEqual(actual, distance)
                self.assertLessEqual(actual, 20)

    def test_invalid_values_are_rejected_before_device_access(self):
        for lat, lon in [("nan", 0), (0, "inf"), (91, 0), (0, -181), ("", 0)]:
            with self.subTest(latitude=lat, longitude=lon), self.assertRaises(UserError):
                coordinates({"latitude": lat, "longitude": lon})

    def test_zero_and_negative_coordinates_are_valid(self):
        self.assertEqual(coordinates({"latitude": "0", "longitude": "-74.045843"}), (0, -74.045843))


if __name__ == "__main__":
    unittest.main()
