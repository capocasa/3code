## Wire-level assertions for vision content: whatever else a family's
## request builder does (deepseek's reasoning knobs are the motivating
## case — thinking.type/reasoning_effort plus the reasoning_content
## backfill it demands on assistant history), the user message's image
## content array must reach the endpoint verbatim. Uses the httpStub
## transport, which records the outgoing body in `lastHttpStubBody`.
##
## Compiled with `-d:httpStub` via test_http_nonstream.nims.

import std/[base64, json, os, strutils, unittest]
import threecode/[api, attachments, images, types, runtime, ui]

suite "vision content on the wire (deepseek)":

  setup:
    streamingEnabled = false
    resetHttpStubIdx()
    lastHttpStubBody = ""

  teardown:
    streamingEnabled = true
    closeCachedStreamConn()

  proc okReply(name: string) =
    let path = getTempDir() / name
    writeFile(path, """[{
      "choices": [{"index": 0, "message": {"content": "ok"},
        "finish_reason": "stop"}],
      "usage": {"prompt_tokens": 10, "completion_tokens": 3, "total_tokens": 13}
    }]""")
    runtime.put("http_stub_responses", path)

  let dataUri = "data:image/jpeg;base64,/9j/4AAQSkZJRgABAQ"

  proc imageTurn(): JsonNode =
    %*[
      {"role": "user", "content": "look"},
      {"role": "assistant", "content": "reading it"},
      {"role": "user", "content": [
        {"type": "text", "text": "attached: tiny.png (image read)"},
        {"type": "image_url", "image_url": {"url": dataUri}}]}]

  test "first-party deepseek sends image blocks with its thinking knobs":
    # deepseek.deepseek-flash is curated vision; its request carries
    # thinking.type + reasoning_effort (omitting temperature by default)
    # and backfills reasoning_content on assistant history. None of that
    # may flatten the image content array.
    okReply("tc_vision_ds_first.json")
    let p = Profile(name: "deepseek.deepseek-flash",
                    url: "https://api.deepseek.com/v1", key: "k",
                    model: "deepseek-flash", family: "deepseek",
                    reasoning: "low")
    var usage: Usage
    discard callModel(p, imageTurn(), usage, 0)
    let body = parseJson(lastHttpStubBody)
    check body{"thinking"}{"type"}.getStr == "enabled"
    check body{"reasoning_effort"}.getStr == "low"
    check not body.hasKey("temperature")
    let msgs = body{"messages"}
    check msgs.len == 3
    check msgs[1]{"reasoning_content"}.getStr == ""
    let content = msgs[2]{"content"}
    check content.kind == JArray
    check content.len == 2
    check content[0]{"type"}.getStr == "text"
    check "attached: tiny.png" in content[0]{"text"}.getStr
    check content[1]{"type"}.getStr == "image_url"
    check content[1]{"image_url"}{"url"}.getStr == dataUri

  test "captured draft images reach the provider in exact order and format":
    okReply("tc_vision_draft_attachments.json")
    let work = getTempDir() / ("vision-draft-wire-" & $getCurrentProcessId())
    removeDir(work)
    createDir(work)
    defer: removeDir(work)
    let fixtureRoot = getCurrentDir() / "testdata/images"
    let drafts = @[
      SubmittedAttachment(id: AttachmentId(1), offset: 0,
        data: readFile(fixtureRoot / "tiny.png"), mimeType: "image/png",
        sourceName: work / "private-first.png"),
      SubmittedAttachment(id: AttachmentId(2), offset: "[Image #1] compare ".len,
        data: readFile(fixtureRoot / "tiny.gif"), mimeType: "image/gif",
        sourceName: work / "private-second.gif")]
    let built = buildUserMessage(
      %*[%*{"role": "user", "content": "earlier"}], " compare ",
      vision = true, imgDir = work / "delivered", attachments = drafts)
    require built.kind == JArray
    check built.len == 3
    let p = Profile(name: "deepseek.deepseek-flash",
      url: "https://api.deepseek.com/v1", key: "k",
      model: "deepseek-flash", family: "deepseek", reasoning: "low")
    var usage: Usage
    discard callModel(p, %*[
      {"role": "user", "content": "earlier"},
      {"role": "user", "content": built}], usage, 0)
    let content = parseJson(lastHttpStubBody){"messages"}[1]{"content"}
    require content.kind == JArray
    check content.len == 3
    check content[0]{"type"}.getStr == "text"
    check content[0]{"text"}.getStr == " compare "
    for index, fixture in ["tiny.png", "tiny.gif"]:
      let (expected, encodeError) = encodeForVision(
        fixtureRoot / fixture, work / "expected", index + 1)
      require encodeError == ""
      let expectedUri = "data:image/" & expected.format & ";base64," &
        encode(readFile(expected.path))
      check content[index + 1]{"type"}.getStr == "image_url"
      check content[index + 1]{"image_url"}{"url"}.getStr == expectedUri
      let uri = content[index + 1]{"image_url"}{"url"}.getStr
      check decode(uri[uri.find(',') + 1 ..^ 1]) == readFile(expected.path)
    check work / "private-first.png" notin lastHttpStubBody
    check work / "private-second.gif" notin lastHttpStubBody
    check "3code-draft-" notin lastHttpStubBody
    for path in walkFiles(work / "delivered" / "*"):
      check not path.extractFilename.startsWith("3code-draft-")

  test "hosted deepseek (openrouter surface) sends image blocks too":
    # OpenRouter takes normalized reasoning.effort instead of thinking.type;
    # same invariant for the image content.
    okReply("tc_vision_ds_hosted.json")
    let p = Profile(name: "openrouter.deepseek/deepseek-v4.1-flash",
                    url: "https://openrouter.ai/api/v1", key: "k",
                    model: "deepseek/deepseek-v4.1-flash",
                    family: "deepseek", reasoning: "off")
    var usage: Usage
    discard callModel(p, imageTurn(), usage, 0)
    let body = parseJson(lastHttpStubBody)
    check body{"reasoning"}{"effort"}.getStr == "none"
    check body{"thinking"} == nil
    check not body.hasKey("temperature")
    let content = body{"messages"}[2]{"content"}
    check content.kind == JArray
    check content[1]{"image_url"}{"url"}.getStr == dataUri
