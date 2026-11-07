"""Parse MeshCoreMock's frames with meshcore_py's own reader, for ParserCrossCheckTests.

Dev-time only. Pinned to meshcore_py c5ffc38 (c5ffc383730db311ac91b5ef5067e2808584ef92,
https://github.com/meshcore-dev/meshcore_py). meshcore_py is never linked into, copied
into or shipped with MeshCoreKit: this script imports it from a local clone, which it
reads as data. Run it with `python -I` so nothing from the current directory is imported.

Usage:
    python -I parse-with-meshcore-py.py <meshcore_py src dir> <frames.json> <parsed.json>

<frames.json> is Tests/MeshCoreKitTests/Fixtures/mock-frames.json, a list of
{"name", "hex"}. <parsed.json> is written as a list of {"name", "hex", "event", "fields"},
bytes as hex. Exits non-zero if a frame produces no event, or more than one.
"""
import asyncio
import json
import sys


def main():
    if len(sys.argv) != 4:
        sys.exit("usage: parse-with-meshcore-py.py <meshcore_py src dir> <frames.json> <parsed.json>")
    src_dir, frames_path, parsed_path = sys.argv[1:4]
    sys.path.insert(0, src_dir)
    asyncio.run(parse(frames_path, parsed_path))


def to_json(value):
    if isinstance(value, (bytes, bytearray)):
        return value.hex()
    if isinstance(value, dict):
        return {str(k): to_json(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [to_json(v) for v in value]
    return value


async def parse(frames_path, parsed_path):
    from meshcore.events import EventDispatcher, EventType
    from meshcore.reader import MessageReader

    event_types = [
        EventType.SELF_INFO, EventType.DEVICE_INFO, EventType.NEXT_CONTACT, EventType.NEW_CONTACT,
        EventType.CHANNEL_INFO, EventType.MSG_SENT, EventType.CONTACT_MSG_RECV,
        EventType.CHANNEL_MSG_RECV, EventType.CHANNEL_DATA_RECV, EventType.RAW_DATA,
        EventType.ACK, EventType.BATTERY, EventType.OK, EventType.ERROR,
    ]

    with open(frames_path) as f:
        frames = json.load(f)

    dispatcher = EventDispatcher()
    seen = []

    def record(event):  # sync callback: the dispatcher runs it inline
        seen.append(event)

    for event_type in event_types:
        dispatcher.subscribe(event_type, record)
    await dispatcher.start()
    reader = MessageReader(dispatcher)

    parsed = []
    failures = []
    for frame in frames:
        seen.clear()
        await reader.handle_rx(bytearray(bytes.fromhex(frame["hex"])))
        await dispatcher.queue.join()
        if len(seen) != 1:
            failures.append(f'{frame["name"]}: {len(seen)} events')
            continue
        event = seen[0]
        parsed.append({
            "name": frame["name"],
            "hex": frame["hex"],
            "event": event.type.name,
            "fields": to_json(event.payload),
        })

    await dispatcher.stop()

    if failures:
        sys.exit("frames without exactly one event: " + "; ".join(failures))

    with open(parsed_path, "w") as f:
        json.dump(parsed, f, indent=2, sort_keys=True)
        f.write("\n")


if __name__ == "__main__":
    main()
