import Foundation
import CryptoKit
import CommonCrypto
import Security

public struct CredentialBundleHeader: Sendable, Equatable {
    public let provider: ProviderID
    public let alias: String?
    public let exportedAt: String?
    public let isEncrypted: Bool
    public let isRawProfileFallback: Bool

    public init(
        provider: ProviderID,
        alias: String? = nil,
        exportedAt: String? = nil,
        isEncrypted: Bool,
        isRawProfileFallback: Bool = false
    ) {
        self.provider = provider
        self.alias = alias
        self.exportedAt = exportedAt
        self.isEncrypted = isEncrypted
        self.isRawProfileFallback = isRawProfileFallback
    }
}

public struct DecodedCredentialBundle: Sendable, Equatable {
    public let provider: ProviderID
    public let suggestedAlias: String?
    public let email: String?
    public let authMode: String?
    public let planLabel: String?
    public let rawProfileJSON: Data

    public init(
        provider: ProviderID,
        suggestedAlias: String? = nil,
        email: String? = nil,
        authMode: String? = nil,
        planLabel: String? = nil,
        rawProfileJSON: Data
    ) {
        self.provider = provider
        self.suggestedAlias = suggestedAlias
        self.email = email
        self.authMode = authMode
        self.planLabel = planLabel
        self.rawProfileJSON = rawProfileJSON
    }
}

public struct ExportedCredentialResult: Sendable, Equatable {
    public let provider: ProviderID
    public let alias: String
    public let isEncrypted: Bool
    public let jsonData: Data
    public let shareableText: String
    public let suggestedFilename: String

    public init(
        provider: ProviderID,
        alias: String,
        isEncrypted: Bool,
        jsonData: Data,
        shareableText: String,
        suggestedFilename: String
    ) {
        self.provider = provider
        self.alias = alias
        self.isEncrypted = isEncrypted
        self.jsonData = jsonData
        self.shareableText = shareableText
        self.suggestedFilename = suggestedFilename
    }
}

public struct ImportedCredentialResult: Sendable, Equatable {
    public let provider: ProviderID
    public let alias: String
    public let email: String?
    public let overwroteExisting: Bool

    public init(
        provider: ProviderID,
        alias: String,
        email: String? = nil,
        overwroteExisting: Bool
    ) {
        self.provider = provider
        self.alias = alias
        self.email = email
        self.overwroteExisting = overwroteExisting
    }
}

private struct ValidatedProfileMetadata {
    let email: String?
    let authMode: String?
    let planLabel: String?
    let canonicalJSON: Data
    let jsonObject: [String: Any]
}

public enum CredentialBundleCodec {
    public static let formatIdentifier = "agent-switch-credential"
    public static let currentVersion = 1
    public static let textPrefix = "agyswitch1:"
    public static let kdfAlgorithm = "pbkdf2-sha256"
    public static let cipherAlgorithm = "aes-256-gcm"
    public static let defaultPBKDF2Iterations = 210_000
    public static let minPBKDF2Iterations = 10_000
    public static let maxPBKDF2Iterations = 5_000_000
    public static let saltByteCount = 16
    public static let nonceByteCount = 12
    public static let tagByteCount = 16
    public static let keyByteCount = 32

    public static func aadData(for provider: ProviderID) -> Data {
        Data("\(formatIdentifier):v\(currentVersion):\(provider.rawValue)".utf8)
    }

    public static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw AgentSwitchError.invalidCredentialBundle("Failed to generate cryptographically secure random bytes (status \(status)).")
        }
        return Data(bytes)
    }

    public static func derivePBKDF2SHA256Key(
        passphrase: String,
        salt: Data,
        iterations: Int,
        keyByteCount: Int = keyByteCount
    ) throws -> Data {
        guard !passphrase.isEmpty else {
            throw AgentSwitchError.passphraseRequired
        }
        guard iterations >= minPBKDF2Iterations && iterations <= maxPBKDF2Iterations else {
            throw AgentSwitchError.invalidCredentialBundle(
                "PBKDF2 iteration count \(iterations) is outside allowed bounds (\(minPBKDF2Iterations)...\(maxPBKDF2Iterations))."
            )
        }
        guard !salt.isEmpty else {
            throw AgentSwitchError.invalidCredentialBundle("KDF salt cannot be empty.")
        }

        let passwordData = Data(passphrase.utf8)
        var derivedKey = [UInt8](repeating: 0, count: keyByteCount)

        let result = passwordData.withUnsafeBytes { passwordBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordBytes.bindMemory(to: Int8.self).baseAddress,
                    passwordData.count,
                    saltBytes.bindMemory(to: UInt8.self).baseAddress,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(iterations),
                    &derivedKey,
                    keyByteCount
                )
            }
        }

        guard result == kCCSuccess else {
            throw AgentSwitchError.invalidCredentialBundle("PBKDF2 key derivation failed (status \(result)).")
        }

        return Data(derivedKey)
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ string: String) -> Data? {
        let stripped = string.filter { !$0.isWhitespace && !$0.isNewline }
        guard !stripped.isEmpty else { return nil }
        var base64 = stripped
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 {
            return nil
        }
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }

    public static func encode(
        provider: ProviderID,
        alias: String,
        profileJSON: Data,
        passphrase: String?,
        exportedAt: Date = Date(),
        iterations: Int = defaultPBKDF2Iterations,
        saltOverride: Data? = nil,
        nonceOverride: Data? = nil
    ) throws -> ExportedCredentialResult {
        let cleanAlias = try AliasValidator.validate(alias)
        let unwrapped = try unwrapLegacyKeyringIfNeeded(profileJSON)
        let validated = try validateAndExtract(provider: provider, profileJSON: unwrapped)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let exportedAtString = formatter.string(from: exportedAt)

        let isEncrypted = passphrase.map { !$0.isEmpty } ?? false

        var envelope: [String: Any] = [
            "format": formatIdentifier,
            "version": currentVersion,
            "provider": provider.rawValue,
            "alias": cleanAlias,
            "exportedAt": exportedAtString,
            "encrypted": isEncrypted,
        ]

        if let passphrase, !passphrase.isEmpty {
            let salt = try saltOverride ?? randomBytes(count: saltByteCount)
            let nonceBytes = try nonceOverride ?? randomBytes(count: nonceByteCount)
            guard salt.count == saltByteCount else {
                throw AgentSwitchError.invalidCredentialBundle("KDF salt must be \(saltByteCount) bytes.")
            }
            guard nonceBytes.count == nonceByteCount else {
                throw AgentSwitchError.invalidCredentialBundle("Cipher nonce must be \(nonceByteCount) bytes.")
            }

            let keyData = try derivePBKDF2SHA256Key(
                passphrase: passphrase,
                salt: salt,
                iterations: iterations,
                keyByteCount: keyByteCount
            )
            let symmetricKey = SymmetricKey(data: keyData)
            let nonce: AES.GCM.Nonce
            do {
                nonce = try AES.GCM.Nonce(data: nonceBytes)
            } catch {
                throw AgentSwitchError.invalidCredentialBundle("Invalid AES-GCM nonce: \(error.localizedDescription)")
            }

            let aad = aadData(for: provider)
            let sealed: AES.GCM.SealedBox
            do {
                sealed = try AES.GCM.seal(
                    validated.canonicalJSON,
                    using: symmetricKey,
                    nonce: nonce,
                    authenticating: aad
                )
            } catch {
                throw AgentSwitchError.invalidCredentialBundle("Encryption failed: \(error.localizedDescription)")
            }

            envelope["kdf"] = [
                "algorithm": kdfAlgorithm,
                "iterations": iterations,
                "salt": salt.base64EncodedString(),
            ]
            envelope["cipher"] = [
                "algorithm": cipherAlgorithm,
                "nonce": nonceBytes.base64EncodedString(),
                "ciphertext": sealed.ciphertext.base64EncodedString(),
                "tag": sealed.tag.base64EncodedString(),
            ]
        } else {
            envelope["payload"] = validated.jsonObject
        }

        var prettyData = try JSONSerialization.data(
            withJSONObject: envelope,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        prettyData.append(0x0A)

        let compactData = try JSONSerialization.data(
            withJSONObject: envelope,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        let shareableText = "\(textPrefix)\(base64URLEncode(compactData))"
        let suggestedFilename = "\(provider.rawValue)-\(cleanAlias).agyswitch.json"

        return ExportedCredentialResult(
            provider: provider,
            alias: cleanAlias,
            isEncrypted: isEncrypted,
            jsonData: prettyData,
            shareableText: shareableText,
            suggestedFilename: suggestedFilename
        )
    }

    public static func inspect(_ rawData: Data) throws -> CredentialBundleHeader {
        let jsonData = try extractEnvelopeJSONData(from: rawData)
        let object = try parseJSONObject(jsonData)

        if isEnvelopeObject(object) {
            return try parseEnvelopeHeader(object)
        }

        let provider = try detectRawProfileProvider(object)
        return CredentialBundleHeader(
            provider: provider,
            alias: nil,
            exportedAt: nil,
            isEncrypted: false,
            isRawProfileFallback: true
        )
    }

    public static func inspect(text: String) throws -> CredentialBundleHeader {
        try inspect(Data(text.utf8))
    }

    public static func decode(_ rawData: Data, passphrase: String?) throws -> DecodedCredentialBundle {
        let jsonData = try extractEnvelopeJSONData(from: rawData)
        let object = try parseJSONObject(jsonData)

        if isEnvelopeObject(object) {
            let header = try parseEnvelopeHeader(object)
            let payloadData: Data

            if header.isEncrypted {
                guard let passphrase, !passphrase.isEmpty else {
                    throw AgentSwitchError.passphraseRequired
                }
                payloadData = try decryptEnvelopePayload(object, provider: header.provider, passphrase: passphrase)
            } else {
                guard let payloadObject = object["payload"] as? [String: Any] else {
                    throw AgentSwitchError.invalidCredentialBundle("Unencrypted bundle is missing a valid 'payload' object.")
                }
                payloadData = try JSONSerialization.data(withJSONObject: payloadObject, options: [.sortedKeys, .withoutEscapingSlashes])
            }

            let validated = try validateAndExtract(provider: header.provider, profileJSON: payloadData)
            return DecodedCredentialBundle(
                provider: header.provider,
                suggestedAlias: header.alias,
                email: validated.email,
                authMode: validated.authMode,
                planLabel: validated.planLabel,
                rawProfileJSON: validated.canonicalJSON
            )
        }

        let provider = try detectRawProfileProvider(object)
        let validated = try validateAndExtract(provider: provider, profileJSON: jsonData)
        return DecodedCredentialBundle(
            provider: provider,
            suggestedAlias: nil,
            email: validated.email,
            authMode: validated.authMode,
            planLabel: validated.planLabel,
            rawProfileJSON: validated.canonicalJSON
        )
    }

    public static func decode(text: String, passphrase: String?) throws -> DecodedCredentialBundle {
        try decode(Data(text.utf8), passphrase: passphrase)
    }

    // MARK: - Private helpers

    private static func unwrapLegacyKeyringIfNeeded(_ data: Data) throws -> Data {
        guard let raw = String(data: data, encoding: .utf8) else {
            return data
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(KEYRING_PREFIX) else {
            return data
        }
        let base64Part = String(trimmed.dropFirst(KEYRING_PREFIX.lengthOfBytes(using: .utf8)))
        guard let decoded = Data(base64Encoded: base64Part) else {
            throw AgentSwitchError.tokenParseError("Invalid base64 keyring payload.")
        }
        return decoded
    }

    private static func extractEnvelopeJSONData(from rawData: Data) throws -> Data {
        guard let rawString = String(data: rawData, encoding: .utf8) else {
            throw AgentSwitchError.invalidCredentialBundle("Input is not valid UTF-8 text.")
        }
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AgentSwitchError.invalidCredentialBundle("Credential input is empty.")
        }

        if trimmed.hasPrefix(textPrefix) {
            let body = String(trimmed.dropFirst(textPrefix.lengthOfBytes(using: .utf8)))
            guard let decoded = base64URLDecode(body) else {
                throw AgentSwitchError.invalidCredentialBundle("Invalid base64url text in \(textPrefix) bundle.")
            }
            return decoded
        }

        if trimmed.hasPrefix(KEYRING_PREFIX) {
            let base64Part = String(trimmed.dropFirst(KEYRING_PREFIX.lengthOfBytes(using: .utf8)))
            guard let decoded = Data(base64Encoded: base64Part) else {
                throw AgentSwitchError.invalidCredentialBundle("Invalid base64 keyring payload.")
            }
            return decoded
        }

        return Data(trimmed.utf8)
    }

    private static func parseJSONObject(_ data: Data) throws -> [String: Any] {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw AgentSwitchError.invalidCredentialBundle("Input is not valid JSON: \(error.localizedDescription)")
        }
        guard let dict = parsed as? [String: Any] else {
            throw AgentSwitchError.invalidCredentialBundle("Expected a JSON object at top level.")
        }
        return dict
    }

    private static func isEnvelopeObject(_ object: [String: Any]) -> Bool {
        if let format = object["format"] as? String, format == formatIdentifier {
            return true
        }
        return false
    }

    private static func parseEnvelopeHeader(_ object: [String: Any]) throws -> CredentialBundleHeader {
        guard let format = object["format"] as? String, format == formatIdentifier else {
            throw AgentSwitchError.invalidCredentialBundle("Unsupported bundle format.")
        }
        guard let versionNumber = object["version"] as? NSNumber,
              CFGetTypeID(versionNumber) != CFBooleanGetTypeID(),
              versionNumber.intValue == currentVersion,
              versionNumber.doubleValue == Double(currentVersion) else {
            throw AgentSwitchError.invalidCredentialBundle("Unsupported bundle version. Expected version \(currentVersion).")
        }
        guard let providerRaw = object["provider"] as? String,
              let provider = ProviderID(rawValue: providerRaw) else {
            throw AgentSwitchError.invalidCredentialBundle("Unknown or missing provider in bundle.")
        }
        guard let isEncrypted = object["encrypted"] as? Bool else {
            throw AgentSwitchError.invalidCredentialBundle("Bundle is missing boolean 'encrypted' field.")
        }

        var validatedAlias: String?
        if let rawAlias = object["alias"] as? String, !rawAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            validatedAlias = try AliasValidator.validate(rawAlias)
        }
        let exportedAt = object["exportedAt"] as? String

        return CredentialBundleHeader(
            provider: provider,
            alias: validatedAlias,
            exportedAt: exportedAt,
            isEncrypted: isEncrypted,
            isRawProfileFallback: false
        )
    }

    private static func decryptEnvelopePayload(
        _ object: [String: Any],
        provider: ProviderID,
        passphrase: String
    ) throws -> Data {
        guard let kdf = object["kdf"] as? [String: Any] else {
            throw AgentSwitchError.invalidCredentialBundle("Encrypted bundle is missing 'kdf' metadata.")
        }
        guard let kdfAlgo = kdf["algorithm"] as? String, kdfAlgo == kdfAlgorithm else {
            throw AgentSwitchError.invalidCredentialBundle("Unsupported KDF algorithm.")
        }
        guard let iterationsNum = kdf["iterations"] as? NSNumber,
              CFGetTypeID(iterationsNum) != CFBooleanGetTypeID(),
              iterationsNum.doubleValue == Double(iterationsNum.intValue) else {
            throw AgentSwitchError.invalidCredentialBundle("Invalid KDF iterations.")
        }
        let iterations = iterationsNum.intValue
        guard iterations >= minPBKDF2Iterations && iterations <= maxPBKDF2Iterations else {
            throw AgentSwitchError.invalidCredentialBundle(
                "KDF iterations \(iterations) out of allowed range (\(minPBKDF2Iterations)...\(maxPBKDF2Iterations))."
            )
        }
        guard let saltB64 = kdf["salt"] as? String,
              let salt = Data(base64Encoded: saltB64),
              salt.count == saltByteCount else {
            throw AgentSwitchError.invalidCredentialBundle("Invalid KDF salt.")
        }

        guard let cipher = object["cipher"] as? [String: Any] else {
            throw AgentSwitchError.invalidCredentialBundle("Encrypted bundle is missing 'cipher' metadata.")
        }
        guard let cipherAlgo = cipher["algorithm"] as? String, cipherAlgo == cipherAlgorithm else {
            throw AgentSwitchError.invalidCredentialBundle("Unsupported cipher algorithm.")
        }
        guard let nonceB64 = cipher["nonce"] as? String,
              let nonceData = Data(base64Encoded: nonceB64),
              nonceData.count == nonceByteCount else {
            throw AgentSwitchError.invalidCredentialBundle("Invalid cipher nonce.")
        }
        guard let ciphertextB64 = cipher["ciphertext"] as? String,
              let ciphertext = Data(base64Encoded: ciphertextB64) else {
            throw AgentSwitchError.invalidCredentialBundle("Invalid ciphertext encoding.")
        }
        guard let tagB64 = cipher["tag"] as? String,
              let tag = Data(base64Encoded: tagB64),
              tag.count == tagByteCount else {
            throw AgentSwitchError.invalidCredentialBundle("Invalid authentication tag.")
        }

        let keyData = try derivePBKDF2SHA256Key(
            passphrase: passphrase,
            salt: salt,
            iterations: iterations,
            keyByteCount: keyByteCount
        )
        let key = SymmetricKey(data: keyData)
        let nonce: AES.GCM.Nonce
        let sealedBox: AES.GCM.SealedBox
        do {
            nonce = try AES.GCM.Nonce(data: nonceData)
            sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        } catch {
            throw AgentSwitchError.invalidCredentialBundle("Corrupted cipher parameters: \(error.localizedDescription)")
        }

        do {
            return try AES.GCM.open(sealedBox, using: key, authenticating: aadData(for: provider))
        } catch {
            throw AgentSwitchError.invalidPassphrase
        }
    }

    private static func isNonEmptyString(_ value: Any?) -> Bool {
        guard let str = value as? String else { return false }
        return !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func detectRawProfileProvider(_ object: [String: Any]) throws -> ProviderID {
        if let claudeOAuth = object["claudeAiOauth"] as? [String: Any],
           isNonEmptyString(claudeOAuth["accessToken"]) {
            return .claude
        }

        if let token = object["token"] as? [String: Any],
           isNonEmptyString(token["access_token"]),
           isNonEmptyString(token["refresh_token"]) {
            return .antigravity
        }

        let hasCodexSignals =
            isNonEmptyString(object["OPENAI_API_KEY"]) ||
            object["auth_mode"] is String ||
            ((object["tokens"] as? [String: Any]).map { isNonEmptyString($0["access_token"]) } ?? false)
        if hasCodexSignals && object["claudeAiOauth"] == nil && object["token"] == nil {
            return .codex
        }

        if isNonEmptyString(object["access_token"]) &&
            object["claudeAiOauth"] == nil &&
            object["token"] == nil &&
            object["tokens"] == nil {
            return .gemini
        }

        throw AgentSwitchError.invalidCredentialBundle(
            "Unrecognized credential format. Expected an Agent Switch bundle or a valid provider profile JSON."
        )
    }

    private static func validateAndExtract(
        provider: ProviderID,
        profileJSON: Data
    ) throws -> ValidatedProfileMetadata {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let decoder = JSONDecoder()

        switch provider {
        case .antigravity:
            let payload: AntigravityPayload
            do {
                payload = try decoder.decode(AntigravityPayload.self, from: profileJSON)
            } catch {
                throw AgentSwitchError.invalidCredentialBundle("Invalid Antigravity payload: \(error.localizedDescription)")
            }
            guard !payload.token.access_token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !payload.token.refresh_token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentSwitchError.invalidCredentialBundle("Antigravity payload is missing access_token or refresh_token.")
            }
            var canonical = try encoder.encode(payload)
            canonical.append(0x0A)
            let obj = try parseJSONObject(canonical)
            return ValidatedProfileMetadata(
                email: payload.id_token_email,
                authMode: payload.auth_method,
                planLabel: nil,
                canonicalJSON: canonical,
                jsonObject: obj
            )

        case .codex:
            let payload: CodexAuthPayload
            do {
                payload = try decoder.decode(CodexAuthPayload.self, from: profileJSON)
            } catch {
                throw AgentSwitchError.invalidCredentialBundle("Invalid Codex payload: \(error.localizedDescription)")
            }
            let hasAPIKey = payload.isAPIKeyMode
            let hasAccessToken = payload.tokens.map { !$0.access_token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
            guard hasAPIKey || hasAccessToken else {
                throw AgentSwitchError.invalidCredentialBundle("Codex payload must contain either OPENAI_API_KEY or tokens.access_token.")
            }
            var canonical = try payload.encodeAuthJSON()
            canonical.append(0x0A)
            let obj = try parseJSONObject(canonical)
            let identity = payload.decodedIdentity
            return ValidatedProfileMetadata(
                email: identity.email,
                authMode: hasAPIKey ? "apikey" : (payload.auth_mode ?? "chatgpt"),
                planLabel: hasAPIKey ? "API Key" : identity.planType,
                canonicalJSON: canonical,
                jsonObject: obj
            )

        case .claude:
            let payload: ClaudeProfilePayload
            do {
                payload = try decoder.decode(ClaudeProfilePayload.self, from: profileJSON)
            } catch {
                throw AgentSwitchError.invalidCredentialBundle("Invalid Claude payload: \(error.localizedDescription)")
            }
            guard !payload.claudeAiOauth.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentSwitchError.invalidCredentialBundle("Claude payload is missing claudeAiOauth.accessToken.")
            }
            var canonical = try encoder.encode(payload)
            canonical.append(0x0A)
            let obj = try parseJSONObject(canonical)
            return ValidatedProfileMetadata(
                email: payload.email,
                authMode: "oauth",
                planLabel: payload.claudeAiOauth.subscriptionType,
                canonicalJSON: canonical,
                jsonObject: obj
            )

        case .gemini:
            let payload: GeminiCLIProfilePayload
            do {
                payload = try decoder.decode(GeminiCLIProfilePayload.self, from: profileJSON)
            } catch {
                throw AgentSwitchError.invalidCredentialBundle("Invalid Gemini CLI payload: \(error.localizedDescription)")
            }
            guard !payload.access_token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentSwitchError.invalidCredentialBundle("Gemini CLI payload is missing access_token.")
            }
            var canonical = try encoder.encode(payload)
            canonical.append(0x0A)
            let obj = try parseJSONObject(canonical)
            return ValidatedProfileMetadata(
                email: payload.resolvedEmail,
                authMode: "oauth",
                planLabel: nil,
                canonicalJSON: canonical,
                jsonObject: obj
            )
        }
    }

    public static func sanitizeAliasFallback(_ raw: String?) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            return nil
        }
        if s.hasSuffix(".agyswitch") {
            s = String(s.dropLast(".agyswitch".count))
        }
        let replaced = s.map { char -> Character in
            if char.isASCII && (char.isLetter || char.isNumber || char == "-" || char == "_") {
                return char
            }
            return "-"
        }
        let collapsed = String(replaced)
            .replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        guard !collapsed.isEmpty else { return nil }
        return try? AliasValidator.validate(collapsed)
    }
}

public final class CredentialTransferService: @unchecked Sendable {
    public let profileStore: any ProfileStoring

    public init(profileStore: any ProfileStoring = FileProfileStore()) {
        self.profileStore = profileStore
    }

    public func exportProfile(
        provider: ProviderID,
        alias: String,
        passphrase: String?
    ) throws -> ExportedCredentialResult {
        let cleanAlias = try AliasValidator.validate(alias)
        guard let rawData = try profileStore.readProfileData(provider: provider, alias: cleanAlias) else {
            throw AgentSwitchError.profileNotFound(cleanAlias)
        }
        return try CredentialBundleCodec.encode(
            provider: provider,
            alias: cleanAlias,
            profileJSON: rawData,
            passphrase: passphrase
        )
    }

    public func exportProfileToFile(
        provider: ProviderID,
        alias: String,
        destinationURL: URL,
        passphrase: String?
    ) throws -> ExportedCredentialResult {
        let result = try exportProfile(provider: provider, alias: alias, passphrase: passphrase)
        try AtomicFileWriter.writeAtomic(result.jsonData, to: destinationURL, permissions: 0o600)
        return result
    }

    public func inspectInput(_ data: Data) throws -> CredentialBundleHeader {
        try CredentialBundleCodec.inspect(data)
    }

    public func inspectText(_ text: String) throws -> CredentialBundleHeader {
        try CredentialBundleCodec.inspect(text: text)
    }

    public func inspectFile(at url: URL) throws -> CredentialBundleHeader {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw AgentSwitchError.fileIOError("Failed to read \(url.path): \(error.localizedDescription)")
        }
        return try CredentialBundleCodec.inspect(data)
    }

    public func previewImport(_ data: Data, passphrase: String?) throws -> DecodedCredentialBundle {
        try CredentialBundleCodec.decode(data, passphrase: passphrase)
    }

    public func importCredential(
        _ data: Data,
        passphrase: String?,
        aliasOverride: String? = nil,
        force: Bool = false,
        suggestedAliasFallback: String? = nil
    ) throws -> ImportedCredentialResult {
        let decoded = try CredentialBundleCodec.decode(data, passphrase: passphrase)

        let rawAlias: String?
        if let override = aliasOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            rawAlias = override
        } else {
            rawAlias = decoded.suggestedAlias ?? CredentialBundleCodec.sanitizeAliasFallback(suggestedAliasFallback)
        }

        guard let candidate = rawAlias else {
            throw AgentSwitchError.invalidAlias("Please provide a profile alias to import this credential.")
        }

        let cleanAlias = try AliasValidator.validate(candidate)
        let exists = try profileStore.profileExists(provider: decoded.provider, alias: cleanAlias)
        if exists && !force {
            throw AgentSwitchError.profileAlreadyExists(cleanAlias)
        }

        try profileStore.writeProfileData(decoded.rawProfileJSON, provider: decoded.provider, alias: cleanAlias)

        return ImportedCredentialResult(
            provider: decoded.provider,
            alias: cleanAlias,
            email: decoded.email,
            overwroteExisting: exists
        )
    }
}
