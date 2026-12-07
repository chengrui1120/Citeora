import { describe, expect, it } from '@ohos/hypium'
import { CitationTestRunner } from './CitationTestRunner'

export default function citationServiceTest() {
  describe('citationServiceTest', () => {
    it('all_formatters_valid_output', 0, () => {
      // Runs every citation format × 20 sample items (journal/book/thesis/webpage/
      // patent/special chars/missing fields) plus in-text citation checks.
      const failures: number = CitationTestRunner.runAll()
      expect(failures).assertEqual(0)
    })
  })
}
