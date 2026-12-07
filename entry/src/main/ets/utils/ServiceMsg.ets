import { i18n } from '@kit.LocalizationKit'
import { PreferencesUtil } from './PreferencesUtil'

/**
 * Localized user-facing messages for the service layer.
 *
 * Services are static classes without a UI context, so they cannot use
 * $r()/resourceManager directly. This registry keeps zh/en templates keyed by
 * a stable id with {0}..{n} placeholders; format() resolves the template by
 * the app language preference (falling back to the system language for 'auto').
 *
 * NOTE: strings that double as on-disk data (collection folder names such as
 * '未分类') must NOT be moved here — localizing them would orphan existing
 * libraries on language change.
 */
export class ServiceMsg {
  private static readonly ZH: Record<string, string> = {
    'lt_no_export_location': '未选择有效的导出位置',
    'lt_export_done_missing': '导出完成：{0} 篇文献、{1} 个附件，{2} 个缺失附件未导出',
    'lt_export_done': '导出完成：{0} 篇文献、{1} 个附件',
    'lt_export_failed': '导出失败：',
    'lt_not_library_package': '所选文件夹不是 Citeora 文库包：缺少 library.jsonl/library.json',
    'lt_v1_package_label': 'Citeora v1 文库包',
    'lt_package_format_unsupported': '文库包格式或版本不受支持',
    'lt_package_too_many_records_hint': '文库包记录数超过 {0}，请拆分后导入',
    'lt_import_failed': '导入失败：',
    'lt_zotero_rdf_not_found': '未找到 Zotero RDF 文件。请在 Zotero 中选择“导出文库 → Zotero RDF”，然后选择导出的 .rdf 文件',
    'lt_zotero_no_records': 'RDF 中没有找到可导入的 Zotero 文献记录（已识别 {0} 个资源、{1} 个 Zotero 类型）',
    'lt_zotero_too_many_records': 'Zotero 记录数超过 {0}，请按分类拆分导出后导入',
    'lt_zotero_import_done': 'Zotero 导入完成：新增 {0} 篇，合并 {1} 篇，导入 {2} 个 PDF',
    'lt_zotero_missing_pdf_suffix': '；RDF 引用 {0} 个 PDF，其中 {1} 个未随导出包提供',
    'lt_zotero_missing_linked': '链接附件路径 {0}',
    'lt_zotero_missing_stored': 'Zotero 存储路径 {0}',
    'lt_zotero_missing_absolute': '本机绝对路径 {0}',
    'lt_zotero_missing_external': '外部或非便携路径 {0}',
    'lt_zotero_import_failed': 'Zotero 导入失败：',
    'lt_endnote_xml_not_found': '未找到 EndNote XML。请从 EndNote 导出 XML，然后选择导出的 .xml 文件',
    'lt_endnote_no_records': 'EndNote XML 中没有找到可导入的文献记录',
    'lt_endnote_too_many_records': 'EndNote 记录数超过 {0}，请拆分文献库后导入',
    'lt_endnote_import_done': 'EndNote 导入完成：新增 {0} 篇，合并 {1} 篇，导入 {2} 个 PDF',
    'lt_endnote_missing_pdf_suffix': '；XML 引用 {0} 个 PDF，其中 {1} 个未导入',
    'lt_endnote_missing_portable': '.Data/PDF 中缺失 {0}',
    'lt_endnote_still_absolute': '仍为绝对或网络路径 {0}',
    'lt_endnote_unsafe_paths': '非 PDF 或不安全路径 {0}',
    'lt_endnote_import_failed': 'EndNote 导入失败：',
    'lt_legacy_no_records': '未找到可恢复的 metadata.json 文献记录',
    'lt_legacy_restore_done': '旧目录恢复完成：新增 {0} 篇，合并 {1} 篇，恢复 {2} 个附件',
    'lt_legacy_failed_suffix': '，失败 {0} 项',
    'lt_legacy_restore_failed': '旧目录恢复失败：',
    'lt_item_import_no_rollback': '文献 {0} 导入失败，且附件无法安全回滚',
    'lt_merge_import_failed': '已有文献 {0} 的合并导入失败：{1}',
    'lt_import_undone_permission': '导入未完成，已撤销：外部文献目录权限已失效，请在存储设置中重新授权后再试',
    'lt_import_undone_rollback': '导入未完成，已撤销本次新增与合并的数据和附件',
    'lt_import_undone_pdf': '导入未完成：PDF 未能全部写入所选本地文献目录，已撤销本次新增与合并的数据和附件',
    'lt_import_done': '导入完成：新增 {0} 篇，合并 {1} 篇，导入 {2} 个附件',
    'lt_import_incomplete_pdf': '导入未完成：PDF 未能全部写入所选本地文献目录',
    'lt_import_incomplete_check': '导入未完成，请检查文库目录权限和数据文件',
    'lt_import_failed_rolled_back': '导入失败，已撤销本次新增与合并数据：{0}',
    'lt_import_failed_partial_rollback': '导入失败且未能完整回滚，请检查存储目录：{0}',
    'lt_progress_reading': '正在读取库文件…',
    'lt_progress_unzip': '正在解压压缩库…',
    'lt_progress_importing': '正在导入 {0}/{1} · 附件 {2}/{3}',
    'lt_progress_syncing': '正在整理文库目录…',
    'lt_line_invalid_json': '第 {0} 行不是有效 JSON：{1}',
    'lt_jsonl_header_invalid': 'JSONL 文库包头部无效或版本不受支持',
    'lt_jsonl_header_missing': 'JSONL 文库包缺少头部记录',
    'lt_line_invalid_collection': '第 {0} 行分类记录顺序或内容无效',
    'lt_line_invalid_item': '第 {0} 行文献记录无效',
    'lt_package_too_many_records': '文库包记录数超过 {0}',
    'lt_jsonl_duplicate_end': 'JSONL 文库包包含重复结束记录',
    'lt_line_unsupported_type': '第 {0} 行记录类型不受支持',
    'lt_jsonl_incomplete': 'JSONL 文库包未完整写入',
    'lt_count_mismatch': '文献计数校验失败：{0}/{1}',
    'lt_cannot_create_item': '无法创建导入文献',
    'lt_existing_item_missing': '已有文献 {0} 不存在',
    'lt_import_undone_no_rollback': '导入未完成且无法完整回滚，请检查存储目录后重试',
    'lt_jsonl_empty': 'JSONL 文库包为空',
    'lt_jsonl_record_too_large': '单条 JSONL 记录超过 16 MB 安全上限',
    'lt_jsonl_last_record_too_large': '末条 JSONL 记录超过安全上限',
    'lt_jsonl_read_failed': 'JSONL 文库包读取失败：{0}',
    'lt_cleanup_depth_exceeded': '清理目录层级超过安全上限',
    'lt_cleanup_path_escape': '清理路径越出归档根目录：{0}',
    'lt_cleanup_refuse_symlink': '拒绝清理符号链接或联接点：{0}',
    'lt_cleanup_not_directory': '清理目标不是目录：{0}',
    'lt_cleanup_entries_exceeded': '清理条目数超过安全上限',
    'lt_cleanup_refuse_out_of_root': '拒绝清理越界条目：{0}',
    'lt_cleanup_failed': '安全清理失败：{0}',
    'lt_write_file_failed': '写入文件失败：{0}',
    'lt_write_export_failed': '写入导出数据失败：{0}',
    'lt_jsonl_record_too_large_no_resume': '单条 JSONL 记录超过 16 MB 安全上限，无法生成可恢复的文库包',
    'lt_file_empty': '{0} 文件为空',
    'lt_file_too_large': '{0} 超过 {1} MB。为防止内存不足，请拆分导出后分批导入',
    'lt_read_incomplete': '读取不完整：{0}/{1} 字节',
    'lt_read_failed': '{0} 读取失败：{1}',
    'ss_parent_dir_undetermined': '无法从所选文件推导父目录',
    'ss_cannot_use_folder': '无法使用所选文献目录: {0}',
    'ss_parent_permission_denied': '所选文件的父目录访问权限不足，请选择该目录下的其他文件',
    'ss_permission_saved_verify_failed': '目录授权已保存，但读写验证失败',
    'ss_persist_permission_failed': '无法持久化外部文献目录权限: {0}',
    'ss_no_folder_configured': '外部存储模式未配置文献目录，请重新授权',
    'ss_permission_expired': '外部文献目录授权已失效，请重新授权',
    'ss_permission_active_verify_failed': '外部文献目录授权已激活，但读写验证失败，请重新授权',
    'ss_temp_pdf_sha_mismatch': '临时 PDF 的 SHA-256 校验失败',
    'ss_publish_pdf_failed': '发布 PDF 失败：{0}',
    'ss_target_pdf_sha_mismatch': '目标 PDF 的 SHA-256 校验失败',
    'ss_sha_compute_failed': 'SHA-256 计算失败：{0}',
    'ss_temp_copy_sha_mismatch': '临时副本 SHA-256 校验失败',
    'ss_replace_target_failed': '替换目标文件失败：{0}',
    'ss_target_file_sha_mismatch': '目标文件 SHA-256 校验失败',
    'ss_no_target_folder': '未选择有效的目标文件夹',
    'ss_target_permission_unavailable': '目标文件夹授权不可用，请重新选择并授权该目录',
    'ss_target_inside_library': '新位置不能位于当前文库目录内部',
    'ss_switch_copy_failed': '切换失败：{0} 个附件未能复制，原位置保持不变',
    'ss_switch_index_failed': '切换失败：附件索引更新失败，原位置保持不变（{0}）',
    'ss_switch_persist_failed': '切换失败：新的存储配置未能持久化，原位置保持不变',
    'ss_switch_partial_sync': '附件已安全迁移到外部目录，但类别目录或元数据生成未完成；请重试同步以修复目录结构',
    'ss_switch_done': '切换完成：已迁移 {0} 个附件，分类目录已直接写入所选文件夹',
    'ss_switch_old_data_left': '已迁移 {0} 个附件，但旧文库数据未完全清理',
    'ss_unique_temp_failed': '无法创建唯一的迁移临时文件',
    'pv_read_failed': 'PDF 文件读取失败: {0}',
    'pv_file_too_small': '文件太小 ({0} bytes)，可能是错误页面',
    'pv_is_html': '下载的内容是 HTML 而不是 PDF（可能是反爬页面或重定向页面）',
    'pv_is_gzip': '下载的内容是 gzip 压缩的，未正确解压',
    'pv_magic_mismatch': 'PDF 魔数不匹配，头部为: {0}',
    'pv_missing_eof': 'PDF 缺少 %%EOF 尾部标记，文件可能被截断（下载超时）',
    'pv_missing_xref': 'PDF 缺少 xref 交叉引用表，文件结构不完整',
    'mp_no_pdfs': '所选文件夹中没有 PDF 文件'
  }

  private static readonly EN: Record<string, string> = {
    'lt_no_export_location': 'No valid export location selected',
    'lt_export_done_missing': 'Export complete: {0} items, {1} attachments, {2} missing attachments not exported',
    'lt_export_done': 'Export complete: {0} items, {1} attachments',
    'lt_export_failed': 'Export failed: ',
    'lt_not_library_package': 'Selected folder is not a Citeora library package: library.jsonl/library.json missing',
    'lt_v1_package_label': 'Citeora v1 library package',
    'lt_package_format_unsupported': 'Unsupported library package format or version',
    'lt_package_too_many_records_hint': 'Library package exceeds {0} records; split it and import in batches',
    'lt_import_failed': 'Import failed: ',
    'lt_zotero_rdf_not_found': 'Zotero RDF file not found. Export the library as Zotero RDF, then select the exported .rdf file',
    'lt_zotero_no_records': 'No importable Zotero records found in the RDF ({0} resources and {1} Zotero types recognized)',
    'lt_zotero_too_many_records': 'Zotero export exceeds {0} records; split by collection and import separately',
    'lt_zotero_import_done': 'Zotero import complete: {0} added, {1} merged, {2} PDFs imported',
    'lt_zotero_missing_pdf_suffix': '; RDF referenced {0} PDFs, {1} of them not included in the export',
    'lt_zotero_missing_linked': 'Linked attachment paths: {0}',
    'lt_zotero_missing_stored': 'Zotero storage paths: {0}',
    'lt_zotero_missing_absolute': 'Local absolute paths: {0}',
    'lt_zotero_missing_external': 'External or non-portable paths: {0}',
    'lt_zotero_import_failed': 'Zotero import failed: ',
    'lt_endnote_xml_not_found': 'EndNote XML not found. Export XML from EndNote, then select the exported .xml file',
    'lt_endnote_no_records': 'No importable records found in the EndNote XML',
    'lt_endnote_too_many_records': 'EndNote export exceeds {0} records; split the library and import separately',
    'lt_endnote_import_done': 'EndNote import complete: {0} added, {1} merged, {2} PDFs imported',
    'lt_endnote_missing_pdf_suffix': '; XML referenced {0} PDFs, {1} of them not imported',
    'lt_endnote_missing_portable': 'Missing in .Data/PDF: {0}',
    'lt_endnote_still_absolute': 'Still absolute or network paths: {0}',
    'lt_endnote_unsafe_paths': 'Non-PDF or unsafe paths: {0}',
    'lt_endnote_import_failed': 'EndNote import failed: ',
    'lt_legacy_no_records': 'No recoverable records found in metadata.json',
    'lt_legacy_restore_done': 'Legacy folder restore complete: {0} added, {1} merged, {2} attachments restored',
    'lt_legacy_failed_suffix': ', {0} failed',
    'lt_legacy_restore_failed': 'Legacy folder restore failed: ',
    'lt_item_import_no_rollback': 'Import failed for item {0} and attachments could not be rolled back safely',
    'lt_merge_import_failed': 'Merge import failed for existing item {0}: {1}',
    'lt_import_undone_permission': 'Import aborted and rolled back: external library folder permission expired; re-grant it in storage settings and retry',
    'lt_import_undone_rollback': 'Import aborted: newly added and merged data and attachments have been rolled back',
    'lt_import_undone_pdf': 'Import incomplete: not all PDFs were written to the selected local library folder; new and merged data have been rolled back',
    'lt_import_done': 'Import complete: {0} added, {1} merged, {2} attachments imported',
    'lt_import_incomplete_pdf': 'Import incomplete: not all PDFs were written to the selected local library folder',
    'lt_import_incomplete_check': 'Import incomplete; check library folder permissions and data files',
    'lt_import_failed_rolled_back': 'Import failed and new/merged data rolled back: {0}',
    'lt_import_failed_partial_rollback': 'Import failed and rollback was incomplete; check the storage folder: {0}',
    'lt_progress_reading': 'Reading library…',
    'lt_progress_unzip': 'Extracting compressed library…',
    'lt_progress_importing': 'Importing {0}/{1} · attachments {2}/{3}',
    'lt_progress_syncing': 'Finalizing library…',
    'lt_line_invalid_json': 'Line {0} is not valid JSON: {1}',
    'lt_jsonl_header_invalid': 'Invalid JSONL package header or unsupported version',
    'lt_jsonl_header_missing': 'JSONL package is missing its header record',
    'lt_line_invalid_collection': 'Invalid collection record order or content at line {0}',
    'lt_line_invalid_item': 'Invalid item record at line {0}',
    'lt_package_too_many_records': 'Library package exceeds {0} records',
    'lt_jsonl_duplicate_end': 'JSONL package contains a duplicate end record',
    'lt_line_unsupported_type': 'Unsupported record type at line {0}',
    'lt_jsonl_incomplete': 'JSONL package was not written completely',
    'lt_count_mismatch': 'Item count verification failed: {0}/{1}',
    'lt_cannot_create_item': 'Failed to create the imported item',
    'lt_existing_item_missing': 'Existing item {0} does not exist',
    'lt_import_undone_no_rollback': 'Import incomplete and rollback failed; check the storage folder and retry',
    'lt_jsonl_empty': 'JSONL package is empty',
    'lt_jsonl_record_too_large': 'A single JSONL record exceeds the 16 MB safety limit',
    'lt_jsonl_last_record_too_large': 'The last JSONL record exceeds the safety limit',
    'lt_jsonl_read_failed': 'Failed to read JSONL package: {0}',
    'lt_cleanup_depth_exceeded': 'Cleanup directory depth exceeds the safety limit',
    'lt_cleanup_path_escape': 'Cleanup path escapes the archive root: {0}',
    'lt_cleanup_refuse_symlink': 'Refusing to clean symbolic links or junctions: {0}',
    'lt_cleanup_not_directory': 'Cleanup target is not a directory: {0}',
    'lt_cleanup_entries_exceeded': 'Cleanup entry count exceeds the safety limit',
    'lt_cleanup_refuse_out_of_root': 'Refusing to clean out-of-bounds entry: {0}',
    'lt_cleanup_failed': 'Safe cleanup failed: {0}',
    'lt_write_file_failed': 'Failed to write file: {0}',
    'lt_write_export_failed': 'Failed to write export data: {0}',
    'lt_jsonl_record_too_large_no_resume': 'A single JSONL record exceeds the 16 MB safety limit; cannot generate a resumable package',
    'lt_file_empty': '{0} file is empty',
    'lt_file_too_large': '{0} exceeds {1} MB. To avoid running out of memory, split the export and import in batches',
    'lt_read_incomplete': 'Incomplete read: {0}/{1} bytes',
    'lt_read_failed': 'Failed to read {0}: {1}',
    'ss_parent_dir_undetermined': 'Cannot derive the parent folder from the selected file',
    'ss_cannot_use_folder': 'Cannot use the selected library folder: {0}',
    'ss_parent_permission_denied': 'Access to the parent folder of the selected file is insufficient; choose another file under that folder',
    'ss_permission_saved_verify_failed': 'Folder permission saved, but read/write verification failed',
    'ss_persist_permission_failed': 'Cannot persist permission for the external library folder: {0}',
    'ss_no_folder_configured': 'External storage mode has no library folder configured; please re-authorize',
    'ss_permission_expired': 'External library folder permission has expired; please re-authorize',
    'ss_permission_active_verify_failed': 'External library folder permission is active, but read/write verification failed; please re-authorize',
    'ss_temp_pdf_sha_mismatch': 'SHA-256 verification failed for the temporary PDF',
    'ss_publish_pdf_failed': 'Failed to publish PDF: {0}',
    'ss_target_pdf_sha_mismatch': 'SHA-256 verification failed for the target PDF',
    'ss_sha_compute_failed': 'SHA-256 computation failed: {0}',
    'ss_temp_copy_sha_mismatch': 'SHA-256 verification failed for the temporary copy',
    'ss_replace_target_failed': 'Failed to replace the target file: {0}',
    'ss_target_file_sha_mismatch': 'SHA-256 verification failed for the target file',
    'ss_no_target_folder': 'No valid target folder selected',
    'ss_target_permission_unavailable': 'Target folder permission unavailable; re-select and authorize the folder',
    'ss_target_inside_library': 'The new location cannot be inside the current library folder',
    'ss_switch_copy_failed': 'Migration failed: {0} attachments could not be copied; the original location is kept',
    'ss_switch_index_failed': 'Migration failed: attachment index update failed; the original location is kept ({0})',
    'ss_switch_persist_failed': 'Migration failed: the new storage configuration could not be persisted; the original location is kept',
    'ss_switch_partial_sync': 'Attachments were migrated to the external folder safely, but collection folders or metadata generation did not finish; run sync again to repair the folder structure',
    'ss_switch_done': 'Migration complete: {0} attachments migrated; collection folders written directly into the selected folder',
    'ss_switch_old_data_left': '{0} attachments migrated, but old library data was not fully cleaned up',
    'ss_unique_temp_failed': 'Cannot create a unique migration temporary file',
    'pv_read_failed': 'Failed to read the PDF file: {0}',
    'pv_file_too_small': 'File too small ({0} bytes); possibly an error page',
    'pv_is_html': 'Downloaded content is HTML, not a PDF (possibly an anti-bot or redirect page)',
    'pv_is_gzip': 'Downloaded content is gzip-compressed and was not decompressed correctly',
    'pv_magic_mismatch': 'PDF magic number mismatch; header: {0}',
    'pv_missing_eof': 'PDF lacks the %%EOF trailer; the file may be truncated (download timeout)',
    'pv_missing_xref': 'PDF lacks an xref table; the file structure is incomplete',
    'mp_no_pdfs': 'No PDF files found in the selected folder'
  }

  /** 'zh' or 'en', resolved from the app language preference ('auto' follows the system). */
  static currentLanguage(): string {
    const pref: string = PreferencesUtil.getAppLanguage()
    if (pref === 'zh-Hans') {
      return 'zh'
    }
    if (pref === 'en-Latn-US') {
      return 'en'
    }
    try {
      return i18n.System.getSystemLanguage().startsWith('zh') ? 'zh' : 'en'
    } catch (_e) {
      return 'zh'
    }
  }

  /** Resolve a message by id and substitute {0}..{n} placeholders with args. */
  static format(key: string, args?: string[]): string {
    const zh: boolean = ServiceMsg.currentLanguage() === 'zh'
    let template: string = zh ? ServiceMsg.ZH[key] : ServiceMsg.EN[key]
    if (template === undefined || template === '') {
      template = ServiceMsg.ZH[key] ?? key
    }
    if (args !== undefined) {
      for (let i: number = 0; i < args.length; i++) {
        template = template.replace('{' + i.toString() + '}', args[i])
      }
    }
    return template
  }
}
