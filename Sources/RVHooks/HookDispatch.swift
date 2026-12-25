import RVDomain

/// Live hook door. Production and tests pass `HookEvaluateWorld`.
public func hookWire(
    host: HookHost,
    stdin: String,
    world: HookEvaluateWorld
) async -> HookWire {
    let codec = productionHostCodec(host)
    return await hookBody(
        stdin: stdin,
        codec: codec,
        world: world,
        firstCall: { result, command, verdict, unlockCode, askRecorded, voice in
            hookWire(
                from: result,
                command: command,
                using: codec,
                intent: .firstCall(
                    verdict: verdict,
                    unlockCode: unlockCode,
                    askRecorded: askRecorded
                ),
                voice: voice
            )
        }
    )
}

private func hookBody(
    stdin: String,
    codec: any HostCodec,
    world: HookEvaluateWorld,
    firstCall: (
        EvaluationResult, ShellCommand, HostAskVerdict, AllowOnceUnlockMint?, Bool, StopVoice
    ) -> HookWire
) async -> HookWire {
    switch codec.decode(stdin) {
    case .request(let request):
        return await hookSession(of: request) {
            await hookRequestBody(request: request, codec: codec, world: world, firstCall: firstCall)
        }
    case .requests(let first, let rest):
        return await hookSession(of: first) {
            await hookFilesBody([first] + rest, codec: codec, world: world)
        }
    case .foreign:
        return codec.encodeAllow()
    case .sessionStart(let cwd):
        guard let rules = await world.houseRules?(cwd) else { return codec.encodeAllow() }
        return codec.encodeHouseRules(rules.text)
    case .malformed(let malformation):
        return codec.encodeDeny(hookCallStopPresentation(.malformed(malformation), voice: world.voice))
    }
}

/// `body` with the call's session and prompt bound around it.
private func hookSession(of request: HookRequest, _ body: () async -> HookWire) async -> HookWire {
    await HookSessionAttribution.$current.withValue(request.session) {
        await AgentPromptContext.$current.withValue(request.prompt) { await body() }
    }
}

/// A stop about the hook call itself (unreadable payload, no command,
/// rvd's deadline), in the stop shape.
public func hookCallStopPresentation(_ stop: HookCallStop, voice: StopVoice = .plain) -> HookDenyPresentation {
    noticePresentation(hookCallStopNotice(stop, voice: voice))
}

private func hookRequestBody(
    request: HookRequest,
    codec: any HostCodec,
    world: HookEvaluateWorld,
    firstCall: (
        EvaluationResult, ShellCommand, HostAskVerdict, AllowOnceUnlockMint?, Bool, StopVoice
    ) -> HookWire
) async -> HookWire {
    switch request {
    case .file:
        return await hookFilesBody([request], codec: codec, world: world)
    case .shell(_, let command, let cwd, _):
        let result = await world.evaluate(command, cwd)
        let auth = HookAuthorization.project(result: result, cwd: cwd)
        // No asks in the free product: an ask-tier command rvd could take
        // back already ran (an allow arrived); anything else is a plain
        // stop. No unlock code is minted and no pending row is recorded, so
        // no screen offers Allow or Deny.
        // The pack's safer command shows only when rv allows it here.
        let vetted = await world.voice.vetted(for: result, command: command, cwd: cwd, by: world.saferAllowed)
        let counted = world.voice(countingStopOf: result, authorization: auth, request: request, from: vetted)
        let voice = await world.voice(tellingOwnerOf: result, command: command, cwd: cwd, from: counted)
        return firstCall(result, command, auth.verdict, nil, false, voice)
    }
}

/// The files one call names, each judged on its own; the call runs only
/// when every one of them may. A call that carries anything but files was
/// not decoded by this adapter, so nothing of it runs.
private func hookFilesBody(
    _ requests: [HookRequest],
    codec: any HostCodec,
    world: HookEvaluateWorld
) async -> HookWire {
    for request in requests {
        guard case .file(_, let file, let cwd, _) = request else {
            return codec.encodeDeny(hookCallStopPresentation(.malformed(.missingCommand), voice: world.voice))
        }
        guard file.path.isEmpty == false else {
            return codec.encodeDeny(hookCallStopPresentation(.malformed(.missingFile), voice: world.voice))
        }
        let result = await world.evaluateFile(file, cwd)
        if case .allow = result.decision { continue }
        // The card for what a search prints is the one its `rg` gets, with
        // the same way to leave the secret file out.
        if case .deny(let deny) = result.decision, let search = file.search, UnnamedSecretRead(reason: deny.reason) != nil {
            let vetted = await world.voice.vetted(for: result, command: search, cwd: cwd, by: world.saferAllowed)
            return codec.encodeDeny(denyPresentation(
                from: result, command: search, unlockCode: nil, voice: vetted, host: codec.host))
        }
        let vetted = await world.voice.vetted(for: result, cwd: cwd, by: world.saferAllowed)
        return hookFileWire(from: result, using: codec, path: file.path, voice: vetted)
    }
    return codec.encodeAllow()
}

/// File wire: `HookMapper` composes the presentation; a file result that
/// allows composes none and stays allow.
func hookFileWire(
    from result: EvaluationResult,
    using codec: any HostCodec,
    path: FileToolPath? = nil,
    voice: StopVoice = .plain
) -> HookWire {
    guard let presentation = fileDenyPresentation(from: result, path: path, voice: voice, host: codec.host) else {
        return codec.encodeAllow()
    }
    return codec.encodeDeny(presentation)
}
