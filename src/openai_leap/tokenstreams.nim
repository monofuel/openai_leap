## The model transport waits for tokens, not for a fixed total response time.

import
  std/[monotimes, options, os, strutils],
  jsony, libcurl

type
  ModelConnection* = object
    curl: PCurl
    baseUrl, key: string

  ModelResponse* = object
    body*, reasoning*: string
    headers*: seq[(string, string)]
    streamed*: bool

  ModelIdleError* = object of IOError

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

proc postModel*(connection: ModelConnection, path, body: string, idleSeconds: int): ModelResponse =
  ## Wait for Responses or Chat Completions deltas, with complete JSON also supported.
  if path notin ["/responses", "/chat/completions"] or idleSeconds <= 0:
    raise newException(ValueError, "the token stream needs a model endpoint and a positive idle deadline")
  var exchange = Exchange(responsesApi: path == "/responses",
    lastToken: getMonoTime().ticks, idle: idleSeconds.int64 * 1_000_000_000)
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
