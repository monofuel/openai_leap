## The model transport waits for tokens, not for a fixed total response time.

import
  std/[json, monotimes, options, os, strutils],
  jsony, libcurl,
  ./common

type
  ModelConnection* = object
    curl: PCurl
    baseUrl, key: string

  ModelResponse* = object
    body*, reasoning*: string
    headers*: seq[(string, string)]
    streamed*: bool

  ResponsesReply* = object
    output*: seq[ResponseOutput]
    wire*: ModelResponse

  ResponsesEnvelope = object
    output: options.Option[seq[ResponseOutput]]
    status: string
    error: options.Option[JsonNode]

  ModelIdleError* = object of IOError

  TextDeltaCallback* = proc(delta: string) {.closure, gcsafe.}

  AudioChunkCallback* = proc(contentType, chunk: string): bool {.closure, gcsafe.}

  StreamEvent = object
    `type`, delta: string
    response: RawJson

  CompletionDelta = object
    content, reasoning, reasoning_content: string

  CompletionChoice = object
    index: int
    delta: CompletionDelta
    finish_reason: options.Option[string]

  CompletionEvent = object
    choices: seq[CompletionChoice]
    error: RawJson

  CompletedMessage = object
    content: string

  CompletedChoice = object
    message: CompletedMessage

  CompletedChat = object
    choices: array[1, CompletedChoice]

  Exchange = object
    responsesApi, sse, done, timedOut: bool
    lastToken, idle: int64
    error, lineBuffer, eventName, eventData, content, finishReason: string
    answer: ModelResponse
    onTextDelta: TextDeltaCallback

  AudioExchange = object
    timedOut, aborted: bool
    lastToken, idle: int64
    status: clong
    contentType, error, errorBody: string
    onChunk: AudioChunkCallback

const MaxWireBytes = 1_048_576

let curlReady = global_init(GLOBAL_DEFAULT) == E_OK

proc openModelConnection*(baseUrl, key: string): ModelConnection =
  ## Create a serial client for OpenAI-compatible streams with a token idle deadline.
  if not curlReady: raise newException(IOError, "could not initialize the model transport")
  result = ModelConnection(curl: easy_init(), baseUrl: baseUrl, key: key)
  if result.curl == nil: raise newException(IOError, "could not open a model connection")

proc close*(connection: ModelConnection) =
  ## Release the stream client after its last request returns.
  easy_cleanup(connection.curl)

proc addBounded(value: var string, suffix: string) =
  ## Enforce the assembly budget before growing a response buffer.
  if suffix.len > MaxWireBytes - value.len:
    raise newException(ValueError, "model response exceeded its size limit")
  value.add suffix

proc readEvent(exchange: var Exchange) =
  ## Apply one complete provider event and record actual generated deltas.
  let data = move(exchange.eventData)
  let name = move(exchange.eventName)
  if data.len == 0: return
  if data == "[DONE]":
    exchange.done = true
    return
  if exchange.responsesApi:
    let event = fromJson(data, StreamEvent)
    let kind = if event.`type` != "": event.`type` else: name
    if kind.endsWith(".delta") and event.delta.len > 0:
      exchange.lastToken = getMonoTime().ticks
      if "reasoning" in kind: exchange.answer.reasoning.addBounded(event.delta)
      elif kind == "response.output_text.delta" and exchange.onTextDelta != nil:
        exchange.onTextDelta(event.delta)
    case kind
    of "response.completed":
      exchange.answer.body = string(event.response)
      exchange.done = true
    of "response.failed", "response.incomplete", "error":
      raise newException(IOError, "the provider ended the model stream: " & kind)
    else: discard
  else:
    let event = fromJson(data, CompletionEvent)
    if string(event.error) notin ["", "null"]:
      raise newException(IOError, "the provider reported an error in the decision stream")
    for choice in event.choices:
      if choice.index != 0: continue
      let delta = choice.delta
      if delta.content != "" or delta.reasoning != "" or delta.reasoning_content != "":
        exchange.lastToken = getMonoTime().ticks
      if delta.content != "" and exchange.onTextDelta != nil:
        exchange.onTextDelta(delta.content)
      exchange.content.addBounded(delta.content)
      exchange.answer.reasoning.addBounded(delta.reasoning_content)
      exchange.answer.reasoning.addBounded(delta.reasoning)
      if choice.finish_reason.isSome: exchange.finishReason = choice.finish_reason.get()

proc feed(exchange: var Exchange, bytes: string) =
  ## Assemble SSE events regardless of transport chunk boundaries.
  exchange.lineBuffer.addBounded(bytes)
  var first = 0
  while not exchange.done:
    let last = exchange.lineBuffer.find('\n', first)
    if last < 0: break
    let line = exchange.lineBuffer[first ..< last].strip(leading=false, chars={'\r'})
    first = last + 1
    if line == "":
      exchange.readEvent()
    elif line.startsWith("data:"):
      if exchange.eventData.len > 0: exchange.eventData.addBounded("\n")
      exchange.eventData.addBounded(line[5..^1].strip(leading=true, trailing=false, chars={' '}))
    elif line.startsWith("event:"):
      exchange.eventName = line[6..^1].strip()
  if first > 0: exchange.lineBuffer = exchange.lineBuffer[first..^1]

proc readBody(data: cstring, size, count: int, destination: pointer): int {.cdecl, raises: [].} =
  ## Read curl bytes and trap exceptions before returning through C.
  let exchange = cast[ptr Exchange](destination)
  try:
    result = size * count
    if result == 0: return
    var bytes = newString(result)
    copyMem(addr bytes[0], data, result)
    if exchange.sse:
      exchange[].feed(bytes)
      if exchange.done: return 0
    else:
      exchange.answer.body.addBounded(bytes)
  except Exception as error:
    exchange.error = error.msg
    return 0

proc readHeader(data: cstring, size, count: int, destination: pointer): int {.cdecl, raises: [].} =
  ## Track content type and routing receipt headers for the final response.
  let exchange = cast[ptr Exchange](destination)
  result = size * count
  if result == 0: return
  var line = newString(result)
  copyMem(addr line[0], data, result)
  if line.startsWith("HTTP/"):
    exchange.answer.headers.setLen(0)
    exchange.answer.body.setLen(0)
    exchange.sse = false
    return
  let colon = line.find(':')
  if colon <= 0: return
  let name = line[0..<colon].toLowerAscii()
  let value = line[colon+1..^1].strip()
  case name
  of "content-type": exchange.sse = value.toLowerAscii().startsWith("text/event-stream")
  of "x-mle-request-id", "x-model-router-selected-model": exchange.answer.headers.add (name, value)
  else: discard

proc checkIdle(data: pointer, a, b, c, d: int64): int32 {.cdecl, raises: [].} =
  ## Abort a provider that stopped emitting tokens while remaining connected.
  # curl_off_t is a signed 64-bit type in the supported libcurl build.
  let exchange = cast[ptr Exchange](data)
  if getMonoTime().ticks - exchange.lastToken >= exchange.idle:
    exchange.timedOut = true
    return 1

proc postModel*(connection: ModelConnection, path, body: string, idleSeconds: int,
    onTextDelta: TextDeltaCallback = nil): ModelResponse =
  ## Wait for Responses or Chat Completions deltas, with complete JSON also supported.
  if path notin ["/responses", "/chat/completions"] or idleSeconds <= 0:
    raise newException(ValueError, "the token stream needs a model endpoint and a positive idle deadline")
  var exchange = Exchange(responsesApi: path == "/responses",
    lastToken: getMonoTime().ticks, idle: idleSeconds.int64 * 1_000_000_000,
    onTextDelta: onTextDelta)
  let curl = connection.curl
  easy_reset(curl)
  var headers: Pslist
  defer: slist_free_all(headers)
  for header in ["Content-Type: application/json", "Accept: text/event-stream, application/json",
      "Authorization: Bearer " & connection.key]:
    let updated = slist_append(headers, header.cstring)
    if updated == nil: raise newException(IOError, "could not allocate model headers")
    headers = updated
  template set(option: libcurl.Option, value: untyped) =
    if easy_setopt(curl, option, value) != E_OK:
      raise newException(IOError, "could not configure the model connection")
  let url = connection.baseUrl & path
  let ca = getEnv("CURL_CA_BUNDLE", getEnv("SSL_CERT_FILE"))
  set(OPT_URL, url.cstring)
  set(OPT_POST, 1.clong)
  set(OPT_POSTFIELDSIZE, body.len.clong)
  set(OPT_POSTFIELDS, body.cstring)
  set(OPT_HTTPHEADER, headers)
  set(OPT_FOLLOWLOCATION, 1.clong)
  set(OPT_MAXREDIRS, 10.clong)
  set(OPT_CONNECTTIMEOUT, idleSeconds.clong)
  set(OPT_NOSIGNAL, 1.clong)
  set(OPT_ENCODING, "".cstring)
  if ca != "": set(OPT_CAINFO, ca.cstring)
  set(OPT_HEADERFUNCTION, readHeader)
  set(OPT_HEADERDATA, addr exchange)
  set(OPT_WRITEFUNCTION, readBody)
  set(OPT_WRITEDATA, addr exchange)
  set(OPT_XFERINFOFUNCTION, checkIdle)
  set(OPT_XFERINFODATA, addr exchange)
  set(OPT_NOPROGRESS, 0.clong)
  let outcome = easy_perform(curl)
  var status: clong
  discard easy_getinfo(curl, INFO_RESPONSE_CODE, addr status)
  if exchange.timedOut:
    raise newException(ModelIdleError, "model inactivity timeout after " & $idleSeconds & " seconds")
  if exchange.error != "": raise newException(IOError, exchange.error)
  if outcome != E_OK and not (exchange.done and outcome == E_WRITE_ERROR):
    raise newException(IOError, "model connection failed: " & $easy_strerror(outcome))
  if status != 200: raise newException(IOError, "model returned HTTP " & $status & " for " & path)
  if exchange.sse:
    exchange.answer.streamed = true
    if not exchange.responsesApi:
      if exchange.finishReason != "stop":
        raise newException(IOError, "the model did not finish its structured answer")
      exchange.answer.body = toJson(CompletedChat(choices: [CompletedChoice(
        message: CompletedMessage(content: exchange.content))]))
    elif not exchange.done or exchange.answer.body in ["", "null"]:
      raise newException(IOError, "the model stream ended without a complete response")
  move(exchange.answer)

proc writePresent(text: var string, value: auto) =
  ## Serialize typed Responses values with absent optional fields omitted.
  mixin dumpHook
  var comma = false
  text.add '{'
  template field(key, fieldValue: untyped) =
    if comma: text.add ','
    comma = true
    text.dumpHook(key)
    text.add ':'
    text.dumpHook(fieldValue)
  for key, fieldValue in value.fieldPairs:
    when fieldValue is options.Option:
      if fieldValue.isSome: field(key, fieldValue.get())
    else:
      field(key, fieldValue)
  text.add '}'

proc dumpHook(text: var string, value: ResponseInputContent) =
  ## Serialize one typed input part.
  if value == nil: text.add "null"
  else: text.writePresent(value[])

proc dumpHook*(text: var string, value: ResponseInput) =
  ## Preserve the fields supplied for each input message or tool call.
  if value == nil: text.add "null"
  else: text.writePresent(value[])

proc dumpHook(text: var string, value: ResponseTool) =
  ## Keep optional tool descriptions and schemas absent unless supplied.
  if value == nil: text.add "null"
  else: text.writePresent(value[])

proc responseRequestBody*(request: CreateResponseReq): string =
  ## Encode the typed request as it will be sent over the streaming endpoint.
  if request == nil: raise newException(ValueError, "a Responses request is required")
  var fields = request[]
  fields.stream = some(true)
  result.writePresent(fields)

proc streamResponse*(connection: ModelConnection, request: CreateResponseReq, idleSeconds: int,
    onTextDelta: TextDeltaCallback = nil): ResponsesReply =
  ## Read typed Responses output with an inactivity deadline refreshed by token events.
  let wire = connection.postModel("/responses", responseRequestBody(request), idleSeconds, onTextDelta)
  let envelope = fromJson(wire.body, ResponsesEnvelope)
  if envelope.error.isSome or envelope.status notin ["", "completed"]:
    raise newException(IOError, "provider did not complete the response: " & envelope.status)
  if envelope.output.isNone: raise newException(ValueError, "invalid model response")
  ResponsesReply(output: envelope.output.get(), wire: wire)

proc readAudioHeader(data: cstring, size, count: int, destination: pointer): int {.cdecl, raises: [].} =
  ## Capture HTTP status and Content-Type for streamed audio responses.
  let exchange = cast[ptr AudioExchange](destination)
  result = size * count
  if result == 0: return
  var line = newString(result)
  copyMem(addr line[0], data, result)
  if line.startsWith("HTTP/"):
    exchange.contentType.setLen(0)
    exchange.status = 0
    let parts = line.splitWhitespace()
    if parts.len >= 2:
      try: exchange.status = parseInt(parts[1]).clong
      except ValueError: discard
    return
  let colon = line.find(':')
  if colon <= 0: return
  if line[0..<colon].toLowerAscii() == "content-type":
    exchange.contentType = line[colon+1..^1].strip()

proc readAudioBody(data: cstring, size, count: int, destination: pointer): int {.cdecl, raises: [].} =
  ## Forward streamed audio bytes to the caller and trap exceptions across C.
  let exchange = cast[ptr AudioExchange](destination)
  try:
    result = size * count
    if result == 0: return
    exchange.lastToken = getMonoTime().ticks
    var bytes = newString(result)
    copyMem(addr bytes[0], data, result)
    if exchange.status != 0 and exchange.status != 200:
      if exchange.errorBody.len < 4096: exchange.errorBody.add bytes
      return
    if exchange.onChunk != nil and not exchange.onChunk(exchange.contentType, bytes):
      exchange.aborted = true
      return 0
  except Exception as error:
    exchange.error = error.msg
    return 0

proc checkAudioIdle(data: pointer, a, b, c, d: int64): int32 {.cdecl, raises: [].} =
  ## Abort a stalled audio stream when no bytes arrive within the idle budget.
  let exchange = cast[ptr AudioExchange](data)
  if getMonoTime().ticks - exchange.lastToken >= exchange.idle:
    exchange.timedOut = true
    return 1

proc streamAudioSpeech*(connection: ModelConnection, model, input: string,
    onChunk: AudioChunkCallback, voice = "", responseFormat = "pcm",
    instructions = "", idleSeconds = 60) =
  ## Stream synthesized audio bytes from `/audio/speech` with chunk-level inactivity
  ## handling and early cancellation when `onChunk` returns false.
  if idleSeconds <= 0:
    raise newException(ValueError, "audio speech stream needs a positive idle deadline")
  let payload = %*{
    "model": model,
    "input": input,
    "response_format": responseFormat,
    "stream": true
  }
  if voice.len > 0: payload["voice"] = %voice
  if instructions.len > 0: payload["instructions"] = %instructions
  let body = $payload
  var exchange = AudioExchange(
    lastToken: getMonoTime().ticks,
    idle: idleSeconds.int64 * 1_000_000_000,
    onChunk: onChunk
  )
  let curl = connection.curl
  easy_reset(curl)
  var headers: Pslist
  defer: slist_free_all(headers)
  for header in ["Content-Type: application/json", "Authorization: Bearer " & connection.key]:
    let updated = slist_append(headers, header.cstring)
    if updated == nil: raise newException(IOError, "could not allocate speech headers")
    headers = updated
  template set(option: libcurl.Option, value: untyped) =
    if easy_setopt(curl, option, value) != E_OK:
      raise newException(IOError, "could not configure the speech connection")
  let url = connection.baseUrl & "/audio/speech"
  let ca = getEnv("CURL_CA_BUNDLE", getEnv("SSL_CERT_FILE"))
  set(OPT_URL, url.cstring)
  set(OPT_POST, 1.clong)
  set(OPT_POSTFIELDSIZE, body.len.clong)
  set(OPT_POSTFIELDS, body.cstring)
  set(OPT_HTTPHEADER, headers)
  set(OPT_FOLLOWLOCATION, 1.clong)
  set(OPT_MAXREDIRS, 10.clong)
  set(OPT_CONNECTTIMEOUT, idleSeconds.clong)
  set(OPT_NOSIGNAL, 1.clong)
  if ca != "": set(OPT_CAINFO, ca.cstring)
  set(OPT_HEADERFUNCTION, readAudioHeader)
  set(OPT_HEADERDATA, addr exchange)
  set(OPT_WRITEFUNCTION, readAudioBody)
  set(OPT_WRITEDATA, addr exchange)
  set(OPT_XFERINFOFUNCTION, checkAudioIdle)
  set(OPT_XFERINFODATA, addr exchange)
  set(OPT_NOPROGRESS, 0.clong)
  let outcome = easy_perform(curl)
  var status: clong
  discard easy_getinfo(curl, INFO_RESPONSE_CODE, addr status)
  if exchange.aborted: return
  if exchange.timedOut:
    raise newException(ModelIdleError, "speech inactivity timeout after " & $idleSeconds & " seconds")
  if exchange.error != "": raise newException(IOError, exchange.error)
  if outcome != E_OK:
    raise newException(IOError, "speech connection failed: " & $easy_strerror(outcome))
  if status != 200:
    let detail = if exchange.errorBody.len > 0: ": " & exchange.errorBody.strip() else: ""
    raise newException(IOError, "speech endpoint returned HTTP " & $status & detail)
