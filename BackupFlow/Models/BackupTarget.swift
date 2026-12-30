import SwiftUI

/// Represents the type of backup target (FTP or WebDAV)
enum BackupTarget: String, CaseIterable, Identifiable {
    case ftp = "FTP"
    case sftp = "SFTP"
    case webdav = "WebDAV"
    case s3 = "S3"
    
    var id: String { self.rawValue }
    
    var iconName: String {
        switch self {
        case .ftp: return "network"
        case .sftp: return "lock.shield"
        case .webdav: return "globe"
        case .s3: return "externaldrive.connected.to.line.below"
        }
    }
    
    var displayName: String {
        switch self {
        case .ftp: return "backup.protocol.ftp".localized
        case .sftp: return "backup.protocol.sftp".localized
        case .webdav: return "backup.protocol.webdav".localized
        case .s3: return "backup.protocol.s3".localized
        }
    }
}
