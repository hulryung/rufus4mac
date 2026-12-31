import Foundation

/// Applies Windows User Experience customizations to an already-populated USB volume:
/// writes a composed `autounattend.xml` (if any options are set) and, when bypassing Win11,
/// zeroes `sources/appraiserres.dll` to disable the compatibility appraiser.
///
/// The answer file's UI language is resolved against the medium's own `sources/lang.ini` here —
/// requesting a language the image lacks makes Setup fail with 0x8007000D.
public enum WindowsCustomizer {
    /// Returns the new contents of each file that this changed, by relative path.
    @discardableResult
    public static func apply(usbRoot: String, options: WindowsCustomization,
                             architecture: WindowsArchitecture = .amd64) throws -> [String: Data] {
        let fm = FileManager.default
        var changed: [String: Data] = [:]
        if options.bypassWin11 {
            let appraiser = (usbRoot as NSString).appendingPathComponent("sources/appraiserres.dll")
            if (try? fm.attributesOfItem(atPath: appraiser)) != nil {
                try replaceFile(at: appraiser, with: Data())
                changed["sources/appraiserres.dll"] = Data()
            }
        }
        // The UI language must be one the image ships (a Korean ISO has only ko-KR), so it is read
        // off the medium rather than taken from the Mac. Only relevant when region matching is on.
        var options = options
        if options.regionLocale != nil {
            options.imageUILanguage = WindowsImageLanguage.uiLanguage(root: usbRoot,
                                                                      desired: options.regionLocale)
        }
        if let xml = UnattendBuilder.build(options, architecture: architecture) {
            let path = (usbRoot as NSString).appendingPathComponent("autounattend.xml")
            try replaceFile(at: path, with: Data(xml.utf8))
            changed["autounattend.xml"] = Data(xml.utf8)
        }
        return changed
    }

    /// Remove the old item, then create a new file. If the old item is a link, this removes the link
    /// and does not touch the file it points to.
    private static func replaceFile(at path: String, with data: Data) throws {
        let fm = FileManager.default
        if (try? fm.attributesOfItem(atPath: path)) != nil { try fm.removeItem(atPath: path) }
        try data.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }
}
