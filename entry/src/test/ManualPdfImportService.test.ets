import { describe, expect, it } from '@ohos/hypium'
import { ManualPdfImportService } from '../main/ets/services/ManualPdfImportService'

export default function manualPdfImportServiceTest() {
  describe('ManualPdfImportService', () => {
    it('derives a literature title from picker URI', 0, () => {
      expect(ManualPdfImportService.titleFromUri(
        'file:///storage/Research%20Paper.pdf')).assertEqual('Research Paper')
      expect(ManualPdfImportService.titleFromUri(
        'file:///storage/%E6%96%87%E7%8C%AE.pdf?token=1')).assertEqual('文献')
      expect(ManualPdfImportService.titleFromUri(
        'file:///storage/.pdf')).assertEqual('未命名文献')
    })
  })
}
