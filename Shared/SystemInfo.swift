import Darwin
import Foundation

enum FanitoSystemInfo {
    nonisolated static var versionNumber: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let base = "\(version.majorVersion).\(version.minorVersion)"
        return version.patchVersion == 0 ? base : "\(base).\(version.patchVersion)"
    }

    nonisolated static let buildNumber: String = {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0 else { return "—" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return "—" }
        return String(cString: bytes)
    }()

    nonisolated static func versionDescription(language: AppLanguage = FanitoLocalization.currentLanguage) -> String {
        String(
            format: FanitoLocalization.string("macOS %@ (%@)", language: language),
            locale: language.locale,
            versionNumber, buildNumber
        )
    }
}
