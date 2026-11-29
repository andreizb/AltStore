import Foundation

enum CatalogInstallError: LocalizedError {
    case busy
    case missingPairing
    case invalidDownloadURL
    case downloadFailed
    case invalidChecksum
    case invalidIPA
    case wrongPlatform
    case unsupportedTVOS
    case wrongBundle
    case missingSignature
    case bundleIdentifierInUse(String)
    case remappingRequiresSigning
    case invalidBundleIdentifierMapping

    var errorDescription: String? {
        switch self {
        case .busy:
            return NSLocalizedString("Wait for the current installation or refresh to finish.", comment: "Another app operation is running")
        case .missingPairing:
            return NSLocalizedString("Verify your pairing in Settings before installing apps.", comment: "Install needs pairing")
        case .invalidDownloadURL:
            return NSLocalizedString("This version needs an HTTPS download URL.", comment: "Invalid IPA download URL")
        case .downloadFailed:
            return NSLocalizedString("The server did not return an IPA over HTTPS.", comment: "IPA download error")
        case .invalidChecksum:
            return NSLocalizedString("The IPA checksum differs from the source.", comment: "IPA hash mismatch")
        case .invalidIPA:
            return NSLocalizedString("Could not read the app information in this IPA.", comment: "IPA format error")
        case .wrongPlatform:
            return NSLocalizedString("This IPA does not target an Apple TV device.", comment: "IPA platform mismatch")
        case .unsupportedTVOS:
            return NSLocalizedString("This version is incompatible with the version of tvOS on this Apple TV.", comment: "App operating system requirement")
        case .wrongBundle:
            return NSLocalizedString("The app in this IPA differs from the app listed in the source.", comment: "IPA bundle ID mismatch")
        case .missingSignature:
            return NSLocalizedString("This IPA needs a signature and provisioning profile for your Apple TV.", comment: "IPA signature missing")
        case .bundleIdentifierInUse(let identifier):
            let format = NSLocalizedString("The bundle identifier %@ is already used by AltStore or another app.", comment: "Install bundle identifier collision")
            return String(format: format, identifier)
        case .invalidBundleIdentifierMapping:
            return NSLocalizedString("The app contains bundle identifiers that cannot be remapped to the requested identifier.", comment: "Invalid app identifier mapping")
        case .remappingRequiresSigning:
            return NSLocalizedString("Choose a signing option to keep this app's installed bundle identifier.", comment: "Install update for a renamed app")
        }
    }
}
