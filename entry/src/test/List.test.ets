import localUnitTest from './LocalUnit.test';
import zoteroRdfParserTest from './ZoteroRdfParser.test';
import endnoteXmlParserTest from './EndnoteXmlParser.test';
import manualPdfImportServiceTest from './ManualPdfImportService.test';
import citationServiceTest from './CitationService.test';

export default function testsuite() {
  localUnitTest();
  zoteroRdfParserTest();
  endnoteXmlParserTest();
  manualPdfImportServiceTest();
  citationServiceTest();
}
