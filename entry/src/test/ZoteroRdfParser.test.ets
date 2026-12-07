import { describe, expect, it } from '@ohos/hypium'
import { ZoteroRdfLibrary, ZoteroRdfParser } from '../main/ets/services/ZoteroRdfParser'

const SAMPLE_RDF: string = `<?xml version="1.0"?>
<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
  xmlns:z="http://www.zotero.org/namespaces/export#"
  xmlns:dc="http://purl.org/dc/elements/1.1/"
  xmlns:dcterms="http://purl.org/dc/terms/"
  xmlns:bib="http://purl.org/net/biblio#"
  xmlns:foaf="http://xmlns.com/foaf/0.1/"
  xmlns:prism="http://prismstandard.org/namespaces/basic/2.0/">
  <bib:Article rdf:about="#item_1">
    <z:itemType>journalArticle</z:itemType>
    <dc:title>A Reliable Import</dc:title>
    <dc:date>2025-06-01</dc:date>
    <dcterms:abstract>Summary</dcterms:abstract>
    <bib:authors rdf:nodeID="authors_1"/>
    <dcterms:isPartOf rdf:nodeID="journal_1"/>
    <dc:subject>PDF</dc:subject>
    <dcterms:isReferencedBy rdf:resource="#item_2"/>
    <z:link rdf:resource="#item_5"/>
  </bib:Article>
  <rdf:Seq rdf:nodeID="authors_1">
    <rdf:_1 rdf:nodeID="person_1"/>
  </rdf:Seq>
  <foaf:Person rdf:nodeID="person_1">
    <foaf:givenName>Jane</foaf:givenName>
    <foaf:surname>Doe</foaf:surname>
  </foaf:Person>
  <bib:Journal rdf:nodeID="journal_1">
    <dc:title>Journal of Imports</dc:title>
    <dc:identifier>DOI 10.1000/example</dc:identifier>
    <prism:volume>12</prism:volume>
    <prism:number>3</prism:number>
  </bib:Journal>
  <bib:Memo rdf:about="#item_2">
    <z:itemType>note</z:itemType>
    <rdf:value>Imported note</rdf:value>
  </bib:Memo>
  <rdf:Description rdf:about="#item_5">
    <z:itemType>attachment</z:itemType>
    <z:type>application/pdf</z:type>
    <z:path>files/ITEM5/missing.pdf</z:path>
  </rdf:Description>
  <rdf:Description rdf:about="#collection_1">
    <rdf:type rdf:resource="http://www.zotero.org/namespaces/export#Collection"/>
    <dc:title>Research</dc:title>
    <dcterms:hasPart rdf:resource="#collection_2"/>
  </rdf:Description>
  <rdf:Description rdf:about="#collection_2">
    <rdf:type rdf:resource="http://www.zotero.org/namespaces/export#Collection"/>
    <dc:title>PDF</dc:title>
    <dcterms:hasPart rdf:resource="#item_1"/>
  </rdf:Description>
  <bib:Book rdf:about="#item_3">
    <z:itemType>book</z:itemType>
    <dc:title>DC Creator Test</dc:title>
    <dc:creator>Smith, John</dc:creator>
    <dc:date>2024</dc:date>
  </bib:Book>
  <bib:Article rdf:about="#item_4">
    <z:itemType>journalArticle</z:itemType>
    <dc:title>Inline Author Test</dc:title>
    <bib:authors>
      <rdf:Seq>
        <rdf:li>
          <foaf:Person>
            <foaf:surname>Liu</foaf:surname>
            <foaf:givenName>Liang</foaf:givenName>
          </foaf:Person>
        </rdf:li>
        <rdf:li>
          <foaf:Person>
            <foaf:surname>Zhang</foaf:surname>
            <foaf:givenName>Rui</foaf:givenName>
          </foaf:Person>
        </rdf:li>
      </rdf:Seq>
    </bib:authors>
    <dc:date>2023</dc:date>
  </bib:Article>
</rdf:RDF>`

export default function zoteroRdfParserTest() {
  describe('ZoteroRdfParser', () => {
    it('parses metadata and nested collections', 0, () => {
      const parser: ZoteroRdfParser = new ZoteroRdfParser()
      const library: ZoteroRdfLibrary = parser.parse(SAMPLE_RDF, '/unused')
      expect(library.items.length).assertEqual(3)
      expect(library.collections.length).assertEqual(2)
      expect(library.items[0].item.title).assertEqual('A Reliable Import')
      expect(library.items[0].item.author).assertEqual('Jane Doe')
      expect(library.items[0].item.year).assertEqual(2025)
      expect(library.items[0].item.publication).assertEqual('Journal of Imports')
      expect(library.items[0].item.doi).assertEqual('10.1000/example')
      expect(library.items[0].tags.length).assertEqual(1)
      expect(library.items[0].notes.length).assertEqual(1)
      expect(library.items[0].collectionKeys.length).assertEqual(1)
      expect(library.pdfAttachmentReferences).assertEqual(1)
      expect(library.missingAttachments).assertEqual(1)
      expect(library.missingOtherAttachments).assertEqual(1)
      expect(library.items[1].item.title).assertEqual('DC Creator Test')
      expect(library.items[1].item.author).assertEqual('Smith, John')
      expect(library.items[1].item.year).assertEqual(2024)
      expect(library.items[2].item.title).assertEqual('Inline Author Test')
      expect(library.items[2].item.author).assertEqual('Liang Liu, Rui Zhang')
      expect(library.items[2].item.year).assertEqual(2023)
    })

    it('rejects XML entity declarations', 0, () => {
      const parser: ZoteroRdfParser = new ZoteroRdfParser()
      let rejected: boolean = false
      try {
        parser.parse(
          '<!DOCTYPE rdf:RDF [<!ENTITY x SYSTEM "file:///tmp/x">]><rdf:RDF>&x;</rdf:RDF>',
          '/unused')
      } catch (_e) {
        rejected = true
      }
      expect(rejected).assertTrue()
    })

    it('keeps an imported article link separate from a local PDF attachment', 0, () => {
      const parser: ZoteroRdfParser = new ZoteroRdfParser()
      const library: ZoteroRdfLibrary = parser.parse(SAMPLE_RDF, '/unused')
      expect(library.items[0].item.link).assertEqual('')
      expect(library.pdfAttachmentReferences).assertEqual(1)
      expect(library.missingAttachments).assertEqual(1)
    })

    it('rejects truncated RDF instead of importing partial records', 0, () => {
      const parser: ZoteroRdfParser = new ZoteroRdfParser()
      let rejected: boolean = false
      try {
        parser.parse('<rdf:RDF><bib:Article><dc:title>Partial</dc:title>', '/unused')
      } catch (_e) {
        rejected = true
      }
      expect(rejected).assertTrue()
    })
  })
}
