import ContainerizationEXT4
import Foundation
import SystemPackage

@_spi(Testing) public enum PreparedImageInspection {
    public static func export(image: URL, to archive: URL) throws {
        let reader = try EXT4.EXT4Reader(blockDevice: FilePath(image.path))
        try reader.export(archive: FilePath(archive.path))
    }
}
