import { picker } from '@kit.CoreFileKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { StorageService } from '../services/StorageService'

export class FolderPickerHelper {
  static applyFolderSelectMode(options: picker.DocumentSelectOptions): void {
    if (canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection')) {
      options.selectMode = picker.DocumentSelectMode.FOLDER
    }
  }

  static isFolderUri(uri: string): boolean {
    return FolderPickerHelper.resolveUsableDirectory(uri).length > 0
  }

  /** Return the URI/path accepted by fileIo for this authorized directory. */
  static resolveUsableDirectory(uri: string): string {
    if (FolderPickerHelper.isDirectory(uri)) return uri
    const path: string = StorageService.uriToPath(uri)
    if (path !== uri && FolderPickerHelper.isDirectory(path)) return path
    return ''
  }

  private static isDirectory(uriOrPath: string): boolean {
    if (uriOrPath.length === 0) return false
    try {
      const stat: fs.Stat = fs.statSync(uriOrPath)
      return stat.isDirectory()
    } catch (_e) {
      try {
        // Some authorized/cloud directory URIs can be listed but cannot be
        // resolved by statSync until their provider materializes the path.
        fs.listFileSync(uriOrPath)
        return true
      } catch (_listError) {
        return false
      }
    }
  }
}
