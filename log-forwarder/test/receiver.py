import asyncio


async def handle(reader, writer):
    while True:
        data = await reader.read(65536)
        if not data:
            break
        with open("/data/raw.log", "ab") as f:
            f.write(data)
    writer.close()


async def main():
    server = await asyncio.start_server(handle, "0.0.0.0", 514)
    async with server:
        await server.serve_forever()


asyncio.run(main())
