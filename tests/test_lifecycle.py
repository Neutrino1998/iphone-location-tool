import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from backend import Controller, UserError, Worker, coordinates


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


class CoordinateTests(unittest.TestCase):
    def test_invalid_values_are_rejected_before_device_access(self):
        for lat, lon in [("nan", 0), (0, "inf"), (91, 0), (0, -181), ("", 0)]:
            with self.subTest(latitude=lat, longitude=lon), self.assertRaises(UserError):
                coordinates({"latitude": lat, "longitude": lon})

    def test_zero_and_negative_coordinates_are_valid(self):
        self.assertEqual(coordinates({"latitude": "0", "longitude": "-74.045843"}), (0, -74.045843))


if __name__ == "__main__":
    unittest.main()
