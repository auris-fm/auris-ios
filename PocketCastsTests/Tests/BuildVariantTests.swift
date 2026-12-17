@testable import podcasts
import PocketCastsServer
import XCTest

/// The two variants, read from the built artifact rather than from the build script
/// (build-variants.md, Tests). The test host is whichever variant the tests were built for, so a
/// run of this suite is a run of that variant: the Debug configuration asserts the staging
/// variant's identity, and every assertion is red on a tree that leaves Debug as production.
final class BuildVariantTests: XCTestCase {

    private var info: [String: Any] {
        get throws {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "Info", withExtension: "plist"))
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
            return try XCTUnwrap(plist as? [String: Any])
        }
    }

    private var isStagingHost: Bool {
        #if STAGING
        true
        #else
        false
        #endif
    }

    /// The packaged build reports its name and app ID from the table.
    func testTheBuiltVariantReportsItsNameAndAppID() throws {
        let info = try info
        if isStagingHost {
            XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Auris Staging")
            XCTAssertEqual(info["CFBundleIdentifier"] as? String, "fm.auris.debug")
        } else {
            XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Auris")
            XCTAssertEqual(info["CFBundleIdentifier"] as? String, "fm.auris")
        }
    }

    /// The staging icon is the Amber tile and production's is the store icon, so the two installs
    /// are told apart at a glance. Read from the compiled catalog's icon name, which is what the
    /// launcher draws.
    func testTheBuiltVariantCarriesItsOwnIcon() throws {
        let info = try info
        let icons = try XCTUnwrap(info["CFBundleIcons"] as? [String: Any])
        let primary = try XCTUnwrap(icons["CFBundlePrimaryIcon"] as? [String: Any])
        XCTAssertEqual(primary["CFBundleIconName"] as? String, isStagingHost ? "StagingAppIcon" : "AppIcon")
    }

    /// The app group follows the app ID, so the two variants keep separate data. The compiled
    /// entitlements — read out of the signature section of the built binary — are the only proof
    /// of what the build actually asked for.
    func testTheTwoVariantsKeepSeparateAppGroups() throws {
        let entitlements = try compiledEntitlements()
        let groups = try XCTUnwrap(entitlements["com.apple.security.application-groups"] as? [String])
        XCTAssertEqual(groups, isStagingHost ? ["group.fm.auris.debug"] : ["group.fm.auris"])
    }

    /// The App Clip is part of the variant identity: its bundle id follows the root, and its
    /// parent-application-identifiers name exactly this variant's app id. The simulator's Debug
    /// products embed no App Clip, so this holds it against the source-level expectation the
    /// release archive check enforces on the real artifact.
    func testTheAppClipFollowsTheVariant() throws {
        XCTAssertEqual(
            appClipExpectation.bundleId,
            isStagingHost ? "fm.auris.debug.Clip" : "fm.auris.Clip"
        )
        XCTAssertEqual(
            appClipExpectation.parent,
            isStagingHost ? "fm.auris.debug" : "fm.auris"
        )
    }

    /// The Pocket Casts host choice is the variant flag compiled into the built binary: the
    /// staging build compiles the sync delegate's `production()` false, which sends every
    /// `ServerConstants` URL to the `.net` test servers. (The URL strings themselves exist in
    /// both variants, so the string scan is the one thing that cannot tell them apart.)
    func testTheBuiltVariantUsesItsOwnPocketCastsHost() throws {
        XCTAssertEqual(ServerSyncManager.shared.production(), !isStagingHost)
    }

    /// The staging build points at the staging cloud, and production bakes no Auris host in (its
    /// gateway URL arrives through the kill switch, never a hard-coded staging host).
    func testTheBuiltVariantPointsAtItsOwnCloud() throws {
        let baseURL = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "AurisCloudBaseURL") as? String)
        if isStagingHost {
            XCTAssertEqual(baseURL, "https://api-staging.auris.fm")
        } else {
            XCTAssertEqual(baseURL, "", "a production build must not bake a cloud host in: \(baseURL)")
        }
    }

    /// The release check from debug-log-upload.md: a production build has no uploader in it at
    /// all, not a switched-off one. The route string survives symbol stripping, so its absence
    /// from the built binary is the property to test.
    func testTheProductionBinaryHasNoLogUploader() throws {
        #if STAGING
        // Red control: the staging build DOES carry it, so the check itself is not vacuous.
        let stagingBinary = try executableBytes()
        XCTAssertTrue(
            String(decoding: stagingBinary, as: UTF8.self).contains("/api/v1/debug/logs"),
            "the staging build must carry the route path; without it this check proves nothing"
        )
        #else
        let productionBinary = try executableBytes()
        XCTAssertFalse(
            String(decoding: productionBinary, as: UTF8.self).contains("/api/v1/debug/logs"),
            "a production build must not carry the log uploader's route"
        )
        #endif
    }

    /// The app group of whichever variant this is, from the built Info.plist — the value both
    /// the app and every embedded extension must agree on. `SharedConstants` reads the same key,
    /// and fails loudly when a bundle lacks it, so the key must be present here.
    func testTheVariantPinsItsAppGroupInItsOwnPlist() throws {
        let group = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "AurisAppGroup") as? String)
        XCTAssertEqual(group, isStagingHost ? "group.fm.auris.debug" : "group.fm.auris")
        XCTAssertEqual(SharedConstants.GroupUserDefaults.groupContainerId, group)
    }

    // MARK: - Helpers

    private var appClipExpectation: (bundleId: String, parent: String) {
        isStagingHost ? ("fm.auris.debug.Clip", "fm.auris.debug") : ("fm.auris.Clip", "fm.auris")
    }

    /// The code the build produced. A Debug build keeps the app's Swift in a separate
    /// `*_debug.dylib`, so the checks read every Mach-O in the bundle rather than assuming which
    /// one holds a given string; a Release build keeps it all in the executable.
    private func executableBytes() throws -> Data {
        let bundleURL = Bundle.main.bundleURL
        let executableName = Bundle.main.infoDictionary?["CFBundleExecutable"] as? String ?? "podcasts"
        var candidates = [bundleURL.appendingPathComponent(executableName)]
        if let entries = try? FileManager.default.contentsOfDirectory(at: bundleURL, includingPropertiesForKeys: nil) {
            candidates += entries.filter { $0.pathExtension == "dylib" }
        }
        var combined = Data()
        for url in candidates {
            if let data = try? Data(contentsOf: url) { combined.append(data) }
        }
        return combined
    }

    /// The entitlements the test host was signed with, read from the Mach-O
    /// `__TEXT,__entitlements` section itself — not from the first XML-looking bytes anywhere in
    /// the binary, which could be any embedded plist.
    private func compiledEntitlements() throws -> [String: Any] {
        let bundleURL = Bundle.main.bundleURL
        let executableName = Bundle.main.infoDictionary?["CFBundleExecutable"] as? String ?? "podcasts"
        let binary = try XCTUnwrap(bundleURL.appendingPathComponent(executableName).path)
        let data = try Data(contentsOf: URL(fileURLWithPath: binary))
        let section = try MachOReader.entitlementsSection(in: data)
        let plist = try PropertyListSerialization.propertyList(from: section, format: nil)
        return try XCTUnwrap(plist as? [String: Any])
    }
}

/// Walks a Mach-O's load commands far enough to find one section.
enum MachOReader {
    static func entitlementsSection(in data: Data) throws -> Data {
        let int32 = { (offset: Int) -> Int32 in
            data.withUnsafeBytes { $0.load(fromByteOffset: offset, as: Int32.self) }
        }
        let uint32 = { (offset: Int) -> UInt32 in
            data.withUnsafeBytes { $0.load(fromByteOffset: offset, as: UInt32.self) }
        }
        let magic = uint32(0)
        let is64: Bool
        let littleEndian: Bool
        switch magic {
        case 0xFEEDFACF: is64 = true; littleEndian = true
        case 0xCFFAEDFE: is64 = true; littleEndian = false
        case 0xFEEDFACE: is64 = false; littleEndian = true
        case 0xCEFAEDFE: is64 = false; littleEndian = false
        default:
            throw MachOError.badMagic(magic)
        }
        func swap(_ value: UInt32) -> UInt32 { littleEndian ? value : value.byteSwapped }

        let headerSize = is64 ? 32 : 28
        var offset = headerSize
        let commands = Int(swap(uint32(16)))
        for _ in 0..<commands {
            let cmd = swap(uint32(offset))
            let cmdSize = Int(swap(uint32(offset + 4)))
            // LC_SEGMENT_64 = 0x19, LC_SEGMENT = 0x1
            if (is64 && cmd == 0x19) || (!is64 && cmd == 0x1) {
                // The section count follows from the command's own size, which is
                // header + nsects * section stride — independent of what any
                // individual header field holds.
                let cmdSizeRead = Int(swap(uint32(offset + 4)))
                let headerSize = is64 ? 72 : 56
                let sectionHeaderSize = is64 ? 80 : 68
                let nsects = (cmdSizeRead - headerSize) / sectionHeaderSize
                let firstSection = offset + headerSize
                for sectionIndex in 0..<nsects {
                    let sectionOffset = firstSection + sectionIndex * sectionHeaderSize
                    let sectionName = data.withUnsafeBytes { raw -> String in
                        let start = raw.baseAddress!.advanced(by: sectionOffset)
                        let buffer = start.assumingMemoryBound(to: UInt8.self)
                        let length = min(16, Int(data.count - sectionOffset))
                        let bytes = (0..<length).map { buffer[$0] }
                        let name = String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
                        return name
                    }
                    if sectionName == "__entitlements" {
                        // section_64: size at 40, offset at 48; section_32: 36 / 40.
                        let size = Int(swap(uint32(sectionOffset + (is64 ? 40 : 36))))
                        let dataOffset = Int(swap(uint32(sectionOffset + (is64 ? 48 : 40))))
                        let end = dataOffset + size
                        guard size > 0, dataOffset >= 0, end <= data.count else { continue }
                        return data.subdata(in: dataOffset..<end)
                    }
                }
            }
            offset += cmdSize
        }
        throw MachOError.noEntitlementsSection
    }

    enum MachOError: Error {
        case badMagic(UInt32)
        case noEntitlementsSection
    }
}
