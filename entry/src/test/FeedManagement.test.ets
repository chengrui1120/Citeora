import { describe, expect, it } from '@ohos/hypium'
import { FeedDraft, FeedManagementPlan, FeedOrder } from '../main/ets/model/FeedManagement'
import { RssFeed } from '../main/ets/model/RssFeed'

function source(id: number): RssFeed {
  const feed = new RssFeed()
  feed.id = id
  feed.title = 'Source ' + id
  feed.url = 'https://example.test/' + id
  return feed
}

export default function feedManagementTest() {
  describe('FeedManagement', () => {
    it('moving between nonadjacent positions keeps identity and the article sources unchanged', 0, () => {
      const feeds = [source(3), source(7), source(8), source(15)]
      const drafts = feeds.map((feed: RssFeed) => new FeedDraft(feed))
      const sorted = FeedOrder.move(drafts, 3, 0)
      const plan = new FeedManagementPlan(feeds, sorted, [])
      expect(plan.order.join(',')).assertEqual('15,3,7,8')
      expect(plan.dataChanged).assertFalse()
      expect(drafts[0].id).assertEqual(3)
      expect(sorted[0] === drafts[3]).assertTrue()
      expect(FeedOrder.move(sorted, 1, 4) === sorted).assertTrue()
    })

    it('draft changes stay out of the saved source until the plan is submitted', 0, () => {
      const saved = source(9)
      const draft = new FeedDraft(saved)
      draft.title = '  New name  '
      draft.unreadRetentionDays = 65
      const plan = new FeedManagementPlan([saved], [draft], [])
      expect(saved.title).assertEqual('Source 9')
      expect(saved.unreadRetentionDays).assertEqual(30)
      expect(plan.edits[0].title).assertEqual('New name')
      expect(plan.edits[0].unreadRetentionDays).assertEqual(65)
      expect(plan.edits[0].url).assertEqual(saved.url)
      expect(draft.addressChanged).assertFalse()
    })

    it('rejects incomplete addresses and a removed existing title', 0, () => {
      const saved = source(6)
      const draft = new FeedDraft(saved)
      draft.url = 'https://'
      expect(draft.problem([draft], [saved])).assertEqual('address')
      draft.url = saved.url
      draft.title = '   '
      expect(draft.problem([draft], [saved])).assertEqual('name')
    })

    it('accounts for edge scrolling, bounds and cancellation in both directions', 0, () => {
      expect(FeedOrder.offset(3, 10, 72, -46, -126)).assertEqual(-172)
      expect(FeedOrder.offset(3, 10, 72, -700, 0)).assertEqual(-216)
      expect(FeedOrder.offset(3, 10, 72, 700, 0)).assertEqual(432)
      expect(FeedOrder.shift(4, 2, 5, 72, 210)).assertEqual(-72)
      expect(FeedOrder.shift(4, 6, 1, 72, -340)).assertEqual(72)
      expect(FeedOrder.shift(4, 6, -1, 72, -340)).assertEqual(0)
    })
  })
}
