import { describe, expect, it } from '@ohos/hypium'
import { EndnoteXmlLibrary, EndnoteXmlParser } from '../main/ets/services/EndnoteXmlParser'

const SAMPLE_ENDNOTE_XML: string = `<?xml version="1.0" encoding="UTF-8"?>
<xml>
  <records>
    <record>
      <database name="Research.enl">Research.enl</database>
      <rec-number>42</rec-number>
      <ref-type name="Journal Article">17</ref-type>
      <contributors>
        <authors>
          <author>Doe, <style face="bold">Jane</style></author>
          <author>张, 三</author>
        </authors>
      </contributors>
      <titles>
        <title>A <style face="italic">Reliable</style> EndNote Import</title>
      </titles>
      <periodical><full-title>Journal of Imports</full-title></periodical>
      <dates><year>2026</year></dates>
      <volume>12</volume>
      <number>3</number>
      <pages>10-20</pages>
      <electronic-resource-num>https://doi.org/10.1000/ENDNOTE.42</electronic-resource-num>
      <abstract>XML &amp; attachment mapping</abstract>
      <keywords><keyword>Migration</keyword><keyword>XML</keyword></keywords>
      <notes>General note</notes>
      <research-notes>Research note</research-notes>
      <urls>
        <web-urls><url>https://example.org/article</url></web-urls>
        <pdf-urls>
          <url>internal-pdf://42%2Fpaper.pdf</url>
          <url>internal-pdf://C%3A%5CUsers%5CResearch%5Clinked.pdf</url>
        </pdf-urls>
      </urls>
    </record>
    <record>
      <rec-number>43</rec-number>
      <ref-type name="Book Section">5</ref-type>
      <contributors><authors><author>Smith, John</author></authors></contributors>
      <titles><title>Imported Chapter</title><secondary-title>Imported Book</secondary-title></titles>
      <dates><pub-dates><date>2024-03</date></pub-dates></dates>
      <publisher>Example Press</publisher>
    </record>
  </records>
</xml>`

export default function endnoteXmlParserTest() {
  describe('EndnoteXmlParser', () => {
    it('parses EndNote metadata and portable attachment references', 0, () => {
      const parser: EndnoteXmlParser = new EndnoteXmlParser()
      const library: EndnoteXmlLibrary = parser.parse(SAMPLE_ENDNOTE_XML, '/unused')
      expect(library.items.length).assertEqual(2)
      expect(library.libraryName).assertEqual('Research.enl')
      expect(library.items[0].item.itemType).assertEqual('journalArticle')
      expect(library.items[0].item.title).assertEqual('A Reliable EndNote Import')
      expect(library.items[0].item.author).assertEqual('Doe, Jane; 张, 三')
      expect(library.items[0].item.year).assertEqual(2026)
      expect(library.items[0].item.publication).assertEqual('Journal of Imports')
      expect(library.items[0].item.doi).assertEqual('10.1000/ENDNOTE.42')
      expect(library.items[0].item.link).assertEqual('https://example.org/article')
      expect(library.items[0].tags.length).assertEqual(2)
      expect(library.items[0].notes.length).assertEqual(2)
      expect(library.pdfAttachmentReferences).assertEqual(2)
      expect(library.missingAttachments).assertEqual(2)
      expect(library.missingPortableAttachments).assertEqual(1)
      expect(library.missingExternalAttachments).assertEqual(1)
      expect(library.items[1].item.itemType).assertEqual('bookSection')
      expect(library.items[1].item.publication).assertEqual('Imported Book')
      expect(library.items[1].item.year).assertEqual(2024)
    })

    it('rejects XML entity declarations', 0, () => {
      const parser: EndnoteXmlParser = new EndnoteXmlParser()
      let rejected: boolean = false
      try {
        parser.parse('<!DOCTYPE xml [<!ENTITY x SYSTEM "file:///tmp/x">]><xml>&x;</xml>', '/unused')
      } catch (_e) {
        rejected = true
      }
      expect(rejected).assertTrue()
    })

    it('rejects truncated or mismatched XML instead of partially importing it', 0, () => {
      const parser: EndnoteXmlParser = new EndnoteXmlParser()
      let mismatchedRejected: boolean = false
      let truncatedRejected: boolean = false
      try {
        parser.parse('<xml><records><record></records></xml>', '/unused')
      } catch (_e) {
        mismatchedRejected = true
      }
      try {
        parser.parse('<xml><records><record><titles><title>Partial', '/unused')
      } catch (_e) {
        truncatedRejected = true
      }
      expect(mismatchedRejected).assertTrue()
      expect(truncatedRejected).assertTrue()
    })
  })
}
