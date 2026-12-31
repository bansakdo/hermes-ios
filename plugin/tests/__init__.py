"""No test touches the machine's real Hermes: the gateway's attach and ticket commands are replaced for the whole run, and
connect() and disconnect() publish no status (core would write it to the real home's gateway_state.json).
``RUN_ATTACH`` and ``RUN_TICKETS`` are the real functions, for the tests that run them against a stand-in command."""
from gateway import status

from hermes_app import room_gateway

RUN_ATTACH, RUN_TICKETS = room_gateway.run_attach, room_gateway.run_tickets


async def _never():
    raise AssertionError("a test tried to run a gateway command")


room_gateway.run_attach = room_gateway.run_tickets = _never
status.publish_runtime_status = lambda **fields: 0
