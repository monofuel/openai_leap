## Verify incremental Responses text deltas and streamed audio speech over loopback.

import
  std/[json, net, options, os, strutils],
  openai_leap, openai_leap/tokenstreams

var
  serverPort: Channel[int]
  serverThread: Thread[void]

proc readHttpRequest(client: Socket): tuple[path, body: string] =
  ## Read one HTTP/1.1 request line, headers, and Content-Length body.
  let reqLine = client.recvLine()
  let parts = reqLine.splitWhitespace()
  if parts.len >= 2: result.path = parts[1]
  var size = 0
  while true:
    let line = client.recvLine()
    if line.strip.len == 0: break
    if line.toLowerAscii.startsWith("content-length:"):
      size = parseInt(line.split(':')[1].strip)
  while result.body.len < size:
    result.body.add client.recv(size - result.body.len)

proc mockServer() {.thread.} =
  ## Serve deterministic SSE, chunked PCM, and error responses for tokenstreams tests.
  let listener = newSocket()
  listener.bindAddr(Port(0), "127.0.0.1")
  listener.listen()
  serverPort.send(listener.getLocalAddr()[1].int)
  for _ in 0 ..< 4:
    var client: Socket
    listener.accept(client)
    let (path, body) = readHttpRequest(client)
    if path == "/v1/responses":
      let completed = $(%*{
        "status": "completed",
        "output": [{
          "type": "message",
          "role": "assistant",
          "content": [{"type": "output_text", "text": "Hello world. Ready now."}]
        }]
      })
      client.send(
        "HTTP/1.1 200 OK\r\n" &
        "Content-Type: text/event-stream\r\n" &
        "Connection: close\r\n\r\n"
      )
      client.send("data: " & $(%*{"type": "response.output_text.delta", "delta": "Hello world. "}) & "\n\n")
      sleep(20)
      client.send("data: " & $(%*{"type": "response.output_text.delta", "delta": "Ready now."}) & "\n\n")
      client.send("data: " & $(%*{"type": "response.completed", "response": parseJson(completed)}) & "\n\n")
      client.close()
    elif path == "/v1/audio/speech":
      let req = parseJson(body)
      let input = req["input"].getStr
      if input == "fail":
        let err = """{"error":"bad voice"}"""
        client.send(
          "HTTP/1.1 400 Bad Request\r\n" &
          "Content-Type: application/json\r\n" &
          "Connection: close\r\n" &
          "Content-Length: " & $err.len & "\r\n\r\n" & err
        )
        client.close()
      else:
        let chunk1 = "\x01\x02".repeat(1200)
        let chunk2 = "\x03\x04".repeat(1200)
        try:
          client.send(
            "HTTP/1.1 200 OK\r\n" &
            "Content-Type: audio/pcm;rate=24000;encoding=signed-int;bits=16\r\n" &
            "Transfer-Encoding: chunked\r\n" &
            "Connection: close\r\n\r\n",
            flags = {}
          )
          client.send(toHex(chunk1.len).strip(leading = true, trailing = false, chars = {'0'}) & "\r\n" & chunk1 & "\r\n", flags = {})
          sleep(20)
          client.send(toHex(chunk2.len).strip(leading = true, trailing = false, chars = {'0'}) & "\r\n" & chunk2 & "\r\n", flags = {})
          client.send("0\r\n\r\n", flags = {})
        except CatchableError:
          discard
        client.close()
  listener.close()

proc main() =
  ## Run loopback tests for incremental text deltas and streamed audio speech.
  serverPort.open()
  createThread(serverThread, mockServer)
  let port = serverPort.recv()
  let conn = openModelConnection("http://127.0.0.1:" & $port & "/v1", "test-key")
  defer: conn.close()

  # 1. Incremental Responses SSE deltas fire live while building the final reply.
  var deltas: seq[string]
  let req = CreateResponseReq(
    model: "test-model",
    stream: some(true),
    input: some(@[ResponseInput(
      `type`: "message",
      role: some("user"),
      content: some(@[ResponseInputContent(`type`: "input_text", text: some("hi"))])
    )])
  )
  let reply = conn.streamResponse(req, 10, proc(delta: string) {.closure, gcsafe.} =
    deltas.add delta
  )
  doAssert deltas == @["Hello world. ", "Ready now."], $deltas
  doAssert reply.output.len == 1
  doAssert reply.wire.streamed

  # 2. Chunked PCM audio streaming delivers all bytes and content type.
  var pcm = ""
  var seenCt = ""
  conn.streamAudioSpeech("lfm3-audio-2b", "On my way.",
    proc(contentType, chunk: string): bool {.closure, gcsafe.} =
      seenCt = contentType
      pcm.add chunk
      true
  , voice = "female", responseFormat = "pcm", idleSeconds = 10)
  doAssert "audio/pcm" in seenCt and "rate=24000" in seenCt, seenCt
  doAssert pcm.len == 4800, $pcm.len

  # 3. Returning false from onChunk aborts cleanly without raising.
  var abortedBytes = 0
  conn.streamAudioSpeech("lfm3-audio-2b", "Abort me.",
    proc(contentType, chunk: string): bool {.closure, gcsafe.} =
      abortedBytes += chunk.len
      false
  , voice = "female", responseFormat = "pcm", idleSeconds = 10)
  doAssert abortedBytes > 0 and abortedBytes < 4800, $abortedBytes

  # 4. Non-200 HTTP errors raise a clean IOError.
  var gotHttpErr = false
  var errMsg = ""
  try:
    conn.streamAudioSpeech("lfm3-audio-2b", "fail",
      proc(contentType, chunk: string): bool {.closure, gcsafe.} = true
    , voice = "female", responseFormat = "pcm", idleSeconds = 10)
  except IOError as e:
    errMsg = e.msg
    gotHttpErr = "HTTP 400" in e.msg and "bad voice" in e.msg
  doAssert gotHttpErr, "expected HTTP 400 IOError, got: " & errMsg

  joinThread(serverThread)
  serverPort.close()

  # 5. Connection-refused raises a clean IOError with no memory corruption.
  let deadSock = newSocket()
  deadSock.bindAddr(Port(0), "127.0.0.1")
  let deadPort = deadSock.getLocalAddr()[1].int
  deadSock.close()
  let deadConn = openModelConnection("http://127.0.0.1:" & $deadPort & "/v1", "test-key")
  defer: deadConn.close()
  var gotConnErr = false
  try:
    deadConn.streamAudioSpeech("lfm3-audio-2b", "unreachable",
      proc(contentType, chunk: string): bool {.closure, gcsafe.} = true
    , voice = "female", responseFormat = "pcm", idleSeconds = 5)
  except IOError:
    gotConnErr = true
  doAssert gotConnErr, "expected IOError on unreachable speech endpoint"

when isMainModule:
  main()
