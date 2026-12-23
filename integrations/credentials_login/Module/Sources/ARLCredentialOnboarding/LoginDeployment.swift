import Foundation
import Security
import CryptoKit

/// Final externally reviewed values. The stable requirement binds updates to the same
/// identifier and certificate; each update also needs its own reviewed executable hash.
public enum LoginCredentialIdentityRoute: String, Sendable { case developerID, localCodeCertificate, appleDevelopmentTeam }

public struct LoginCredentialDeployment: Sendable, Equatable {
    public let identityRoute: LoginCredentialIdentityRoute
    public let bundleURL: URL
    public let identifier: String
    public let certificateSHA1: String
    public let teamOU: String
    public let designatedRequirement: String
    public let reviewedArtifactSHA256: String
    public init(bundleURL: URL, identifier: String, certificateSHA1: String, teamOU: String,
                designatedRequirement: String, reviewedArtifactSHA256: String, identityRoute: LoginCredentialIdentityRoute = .developerID) {
        self.identityRoute = identityRoute
        self.bundleURL = bundleURL; self.identifier = identifier; self.certificateSHA1 = certificateSHA1
        self.teamOU = teamOU; self.designatedRequirement = designatedRequirement
        self.reviewedArtifactSHA256 = reviewedArtifactSHA256
    }
    var stableIdentity: String {
        let fields = [identifier, certificateSHA1.uppercased(), teamOU, designatedRequirement] + (identityRoute == .developerID ? [] : [identityRoute.rawValue])
        return SHA256.hash(data: Data(fields.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
    var itemScope: LoginItemScope { identityRoute == .appleDevelopmentTeam ? .teamReentryV1 : .original }
    var receiptDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ARL/CredentialsLogin")
            .appendingPathComponent(stableIdentity, isDirectory: true)
    }
}

struct NativeLoginDeploymentGate: DeploymentGate {
    let deployment: LoginCredentialDeployment
    static let teamCertificateSHA1 = "CD85BA24208488935F9AC0BEC63E4BE6AAE189C4"
    static let teamOU = "LGZF25R84Z"
    static let teamRequirement = "identifier \"local.arl.control\" and anchor apple generic and certificate leaf = H\"CD85BA24208488935F9AC0BEC63E4BE6AAE189C4\" and certificate leaf[subject.OU] = \"LGZF25R84Z\" and certificate 1[field.1.2.840.113635.100.6.2.1] exists and certificate leaf[field.1.2.840.113635.100.6.1.12] exists"
    private func ok(_ status: OSStatus) throws { guard status == errSecSuccess else { throw CredentialError.identityMismatch } }
    private static let verified = VerifiedLoginImage()
    var imageGeneration: UUID? { Self.verified.generation(for: deployment) }
    func verify() throws {
        try Self.verified.check(deployment, full: verifyImage)
    }
    private func verifyImage() throws {
        let p = deployment
        let local = p.identityRoute == .localCodeCertificate
        let team = p.identityRoute == .appleDevelopmentTeam
        if team {
            guard p.identifier == "local.arl.control", p.certificateSHA1.uppercased() == Self.teamCertificateSHA1,
                  p.teamOU == Self.teamOU else { throw CredentialError.identityMismatch }
        }
        if local {
            guard p.identifier == "local.arl.control", p.certificateSHA1.uppercased() == "859332B7FFFBBBB33B80C7B78D30C27D2D81583F", p.teamOU.isEmpty
            else { throw CredentialError.identityMismatch }
        }
        guard p.bundleURL.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL,
              ["local.arl.credential-onboarding", "local.arl.control"].contains(p.identifier),
              p.certificateSHA1.count == 40, p.certificateSHA1.allSatisfy({ $0.isHexDigit }),
              p.reviewedArtifactSHA256.count == 64, p.reviewedArtifactSHA256.allSatisfy({ $0.isHexDigit }),
              (local || !p.teamOU.isEmpty), !p.designatedRequirement.isEmpty,
              let executable = Bundle.main.executableURL,
              let attributes = try? executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let bytes = try? Data(contentsOf: executable, options: .mappedIfSafe),
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == p.reviewedArtifactSHA256.lowercased()
        else { throw CredentialError.deploymentNotApproved }
        var code: SecStaticCode?, requirement: SecRequirement?, info: CFDictionary?, actual: SecRequirement?, text: CFString?
        try ok(SecStaticCodeCreateWithPath(p.bundleURL as CFURL, [], &code))
        try ok(SecRequirementCreateWithString(p.designatedRequirement as CFString, [], &requirement))
        guard let code, let requirement else { throw CredentialError.identityMismatch }
        try ok(SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), requirement))
        var running: SecCode?
        try ok(SecCodeCopySelf([], &running))
        guard let running else { throw CredentialError.identityMismatch }
        try ok(SecCodeCheckValidity(running, [], requirement))
        if team {
            var exactTeam: SecRequirement?
            try ok(SecRequirementCreateWithString(Self.teamRequirement as CFString, [], &exactTeam))
            guard let exactTeam else { throw CredentialError.identityMismatch }
            try ok(SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), exactTeam))
            try ok(SecCodeCheckValidity(running, [], exactTeam))
        }
        try ok(SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info))
        try ok(SecCodeCopyDesignatedRequirement(code, [], &actual))
        guard let actual else { throw CredentialError.identityMismatch }
        try ok(SecRequirementCopyString(actual, [], &text))
        guard let fields = info as? [String: Any],
              fields[kSecCodeInfoIdentifier as String] as? String == p.identifier,
              (local ? fields[kSecCodeInfoTeamIdentifier as String] == nil : fields[kSecCodeInfoTeamIdentifier as String] as? String == p.teamOU),
              let flags = fields[kSecCodeInfoFlags as String] as? NSNumber,
              flags.uint32Value & SecCodeSignatureFlags.runtime.rawValue != 0,
              (fields[kSecCodeInfoPList as String] as? [String: Any])?["CFBundleIdentifier"] as? String == p.identifier,
              text as String? == p.designatedRequirement,
              let certificates = fields[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certificates.first,
              Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data).map({ String(format: "%02X", $0) }).joined() == p.certificateSHA1.uppercased()
        else { throw CredentialError.identityMismatch }
        let entitlements = fields[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:]
        // This local route is deliberately outside App Sandbox and has no DP access-group entitlement.
        guard entitlements["com.apple.security.app-sandbox"] as? Bool != true,
              entitlements["keychain-access-groups"] == nil,
              entitlements["com.apple.security.get-task-allow"] as? Bool != true,
              entitlements["com.apple.security.cs.disable-library-validation"] as? Bool != true,
              entitlements["com.apple.security.cs.allow-dyld-environment-variables"] as? Bool != true
        else { throw CredentialError.identityMismatch }
        // The team route already proved subject OU and the Apple chain with the
        // native exact-leaf requirement above. OU is not a top-level property
        // returned by SecCertificateCopyValues on this system.
        if local || team { return } // All image, identity, entitlement and runtime checks above remain mandatory.
        var failure: Unmanaged<CFError>?
        guard let properties = SecCertificateCopyValues(leaf, [kSecOIDOrganizationalUnitName] as CFArray, &failure) as? [CFString: Any],
              let entry = properties[kSecOIDOrganizationalUnitName] as? [CFString: Any],
              NativeDeploymentGate.matchesOU(entry[kSecPropertyKeyValue], expected: p.teamOU)
        else { throw CredentialError.identityMismatch }
    }
}

// An idle status request goes through several independent authorization boundaries.
// Share only the static image proof. Never cache credentials, ACLs, leases or decisions.
private final class VerifiedLoginImage: @unchecked Sendable {
    private let lock = NSLock()
    private var proof: (LoginCredentialDeployment, BundleChangeMonitor, TimeInterval, UUID)?

    func generation(for deployment: LoginCredentialDeployment) -> UUID? {
        lock.withLock {
            guard let (prior, watch, expires, id) = proof, prior == deployment,
                  ProcessInfo.processInfo.systemUptime < expires, watch.unchanged else { return nil }
            return id
        }
    }

    func check(_ deployment: LoginCredentialDeployment, full: () throws -> Void) throws {
        try lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            if let (prior, watch, expires, _) = proof, prior == deployment, now < expires, watch.unchanged {
                var running: SecCode?, rule: SecRequirement?
                guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
                      SecRequirementCreateWithString(deployment.designatedRequirement as CFString, [], &rule) == errSecSuccess,
                      let rule, SecCodeCheckValidity(running, [], rule) == errSecSuccess,
                      watch.unchanged else {
                    proof = nil
                    throw CredentialError.identityMismatch
                }
                return
            }
            proof = nil
            let watch = deployment.bundleURL == Bundle.main.bundleURL ? BundleChangeMonitor(deployment.bundleURL) : nil
            try autoreleasepool(invoking: full)
            if let watch {
                guard watch.unchanged else { return try autoreleasepool(invoking: full) }
                proof = (deployment, watch, now + 600, UUID())
            }
        }
    }
}

// Register before verification. A synchronous, nonblocking queue read avoids the
// delivery lag of async filesystem callbacks. Unsupported trees use full checks.
final class BundleChangeMonitor {
    private let queue = kqueue()
    private var descriptors: [Int32: stat] = [:]
    private var invalid = false
    private var rootIdentity = stat()
    private let path: String

    init?(_ root: URL) {
        path = root.path
        guard queue >= 0, fcntl(queue, F_SETFD, FD_CLOEXEC) == 0,
              lstat(path, &rootIdentity) == 0, rootIdentity.st_mode & S_IFMT == S_IFDIR else { return nil }
        var limits = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limits) == 0 else { return nil }
        // launchd may start GUI processes with a 256 soft limit. Keep space for
        // sockets and never raise the hard limit or alter other processes.
        if limits.rlim_cur < 8192 {
            limits.rlim_cur = min(8192, limits.rlim_max)
            guard limits.rlim_cur >= 8192, setrlimit(RLIMIT_NOFILE, &limits) == 0 else { return nil }
        }
        guard observe(root), unchanged else { return nil }
    }
    private func observe(_ url: URL) -> Bool {
        guard descriptors.count < 6144 else { return false }
        let original = open(url.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        guard original >= 0 else { return false }
        // Preserve low descriptor numbers for libraries using select(2).
        let fd = fcntl(original, F_DUPFD_CLOEXEC, 1024)
        close(original)
        guard fd >= 0 else { return false }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == rootIdentity.st_dev else { close(fd); return false }
        descriptors[fd] = info
        let events = NOTE_DELETE | NOTE_WRITE | NOTE_EXTEND | NOTE_ATTRIB | NOTE_LINK | NOTE_RENAME | NOTE_REVOKE
        var change = kevent(ident: UInt(fd), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR),
                            fflags: UInt32(events), data: 0, udata: nil)
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { return false }
        if info.st_mode & S_IFMT == S_IFREG { return true }
        guard info.st_mode & S_IFMT == S_IFDIR,
              let children = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        else { return false }
        return children.allSatisfy(observe)
    }
    var unchanged: Bool {
        guard !invalid else { return false }
        invalid = !checkEvents()
        return !invalid
    }
    private func checkEvents() -> Bool {
        var event = kevent(), timeout = timespec(), current = stat()
        guard lstat(path, &current) == 0, current.st_dev == rootIdentity.st_dev,
              current.st_ino == rootIdentity.st_ino else { return false }
        // Reading or mapping signed files can itself deliver NOTE_ATTRIB for
        // atime. Permit only that case, never a write or a changed ctime.
        for _ in 0...descriptors.count {
            let count = kevent(queue, nil, 0, &event, 1, &timeout)
            if count == 0 { return true }
            guard count == 1, event.flags & UInt16(EV_ERROR | EV_EOF) == 0,
                  event.fflags == NOTE_ATTRIB, let fd = Int32(exactly: event.ident),
                  let before = descriptors[fd], fstat(fd, &current) == 0,
                  before.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec,
                  before.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec,
                  before.st_mtimespec.tv_sec == current.st_mtimespec.tv_sec,
                  before.st_mtimespec.tv_nsec == current.st_mtimespec.tv_nsec,
                  before.st_mode == current.st_mode, before.st_size == current.st_size,
                  before.st_flags == current.st_flags, before.st_uid == current.st_uid,
                  before.st_gid == current.st_gid else { return false }
        }
        return false
    }
    deinit {
        if queue >= 0 { close(queue) }
        for fd in descriptors.keys { close(fd) }
    }
}
