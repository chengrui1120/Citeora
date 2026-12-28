/** A terminal FileSync callback, scoped to the operation that observed it.
 * Keep only SDK enum values and our phase, never a URI or a provider message. */
export interface CloudSyncFailure {
  state: number
  error: number
  step: string
}

/** FileSync.SyncProgress uses different codes from individual file downloads.
 * Read numeric values so history also works across SDK versions and languages. */
export class CloudSyncFeedback {
  static packageReason(reason: string, zh: boolean): string {
    if (reason === 'missing') return zh ? '当前设备上暂时找不到云端附件包' : 'Cloud package currently unavailable on this device'
    if (reason === 'unversioned') return zh ? '未取得完整的附件包版本信息' : 'Package verification information is incomplete'
    if (reason === 'size') return zh ? '云端附件包大小与核验前不同' : 'Cloud package size changed'
    if (reason === 'content') return zh ? '云端附件包内容与核验前不同' : 'Cloud package contents changed'
    if (reason === 'unstable') return zh ? '核验期间附件包版本发生变化' : 'Package version changed during verification'
    if (reason === 'read') return zh ? '无法完整读取云端附件包' : 'Could not read the entire cloud package'
    if (reason === 'local') return zh ? '无法确认本机附件与复核前一致' : 'Could not verify the original local attachments'
    if (reason === 'revision') return zh ? '云端附件包版本已变化' : 'Cloud package version changed'
    return ''
  }

  static packageSummary(issues: Record<string, number>, zh: boolean): string {
    const parts: string[] = []
    for (const key of Object.keys(issues)) {
      const count = issues[key]
      const label = CloudSyncFeedback.packageReason(key, zh)
      if (label && Number.isSafeInteger(count) && count > 0) {
        parts.push(label + (zh ? '（' + count + ' 个）' : ' (' + count + ')'))
      }
    }
    return parts.join(zh ? '、' : ', ')
  }

  static state(value: number, zh: boolean): string {
    if (value === 1) return zh ? '文件上传失败' : 'File upload failed'
    if (value === 3) return zh ? '文件下载失败' : 'File download failed'
    if (value === 5) return zh ? '系统已暂停文件同步' : 'The system stopped file sync'
    return zh ? '文件同步未完成' : 'File sync did not finish'
  }

  static reason(error: number, zh: boolean): string {
    if (error === 1) return zh ? '网络不可用' : 'Network unavailable'
    if (error === 2) return zh ? 'Wi-Fi 不可用' : 'Wi-Fi unavailable'
    if (error === 3) return zh ? '设备电量低于 10%' : 'Battery below 10%'
    if (error === 4) return zh ? '设备电量低于 15%' : 'Battery below 15%'
    if (error === 5) return zh ? '华为云空间不足' : 'Huawei Cloud storage is full'
    if (error === 6) return zh ? '本机存储空间不足' : 'Device storage is full'
    if (error === 7) return zh ? '设备温度过高' : 'Device temperature too high'
    if (error === 8) return zh ? '华为云服务暂时不可用' : 'Huawei Cloud is temporarily unavailable'
    return ''
  }

  static title(issue: CloudSyncFailure, zh: boolean): string {
    return CloudSyncFeedback.reason(issue.error, zh) || CloudSyncFeedback.state(issue.state, zh)
  }

  static guidance(issue: CloudSyncFailure, zh: boolean, action: string, pdfs: number): string {
    const reason = CloudSyncFeedback.reason(issue.error, zh)
    const state = CloudSyncFeedback.state(issue.state, zh)
    const cause = reason ? reason + (zh ? '，' : '. ') + state :
      state + (zh ? '，系统未提供具体原因' : '. The system did not specify why')
    const done = pdfs > 0 ? (zh ? '已下载 ' + pdfs + ' 个 PDF。' : pdfs + ' PDFs downloaded. ') : ''
    let when = zh ? '稍后' : 'In a moment'
    if (issue.error === 1) when = zh ? '网络恢复后' : 'Once you are online'
    if (issue.error === 2) when = zh ? '连接可用的 Wi-Fi 后' : 'After connecting to Wi-Fi'
    if (issue.error === 3 || issue.error === 4) when = zh ? '给设备充电后' : 'After charging your device'
    if (issue.error === 5) when = zh ? '华为云空间有足够容量后' : 'Once Huawei Cloud has enough space'
    if (issue.error === 6) when = zh ? '本机有足够可用空间后' : 'Once your device has enough space'
    if (issue.error === 7) when = zh ? '待设备降温后' : 'Once the device cools down'
    if (issue.error === 8) when = zh ? '待云服务恢复后' : 'When Huawei Cloud is available'
    return zh ? cause + '。' + done + when + '点「' + action + '」。' :
      cause + '. ' + done + when + ', select “' + action + '”.'
  }
}
