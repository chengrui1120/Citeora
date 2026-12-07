import { TreeNode, VisibleNode } from '../model/TreeNode'
import { RssFeed } from '../model/RssFeed'
import { Collection } from '../model/Collection'
import { Website } from '../model/Website'
import { WorkspaceTab } from '../model/WorkspaceTab'
import { DBHelper, CollectionSortUpdate } from '../model/DBHelper'
import { RssParser } from '../services/RssParser'
import { WorkspaceSessionManager as TabManager } from '../services/WorkspaceSessionManager'
import { EditFeedDialog } from './EditFeedDialog'
import { PreferencesUtil } from '../utils/PreferencesUtil'
import { applyThemeToAppStorage, DEFAULT_SCHEME_ID, resolveIsDark } from '../utils/ThemePalette'
import { StorageService } from '../services/StorageService'
import { DeleteParticleAnimation } from './DeleteParticleAnimation'
import { hilog } from '@kit.PerformanceAnalysisKit'
import { componentUtils } from '@kit.ArkUI'
import { I18nUtil } from '../utils/I18nUtil'
import { ConfigurationConstant, common } from '@kit.AbilityKit'


const DOMAIN: number = 0xA000
const TAG: string = 'CollectionTree'
const ROOT_MY_LIBRARY: string = 'root_library'
const ROOT_SUBSCRIPTIONS: string = 'root_subscriptions'
const ROOT_WEBSITES: string = 'root_websites'
const COL_UNFILED: string = 'col_unfiled'
const COL_RECENT: string = 'col_recent'
const COL_READING: string = 'col_reading'
const COL_TRASH: string = 'col_trash'

class TreeTraversalEntry {
  node: TreeNode = new TreeNode()
  depth: number = 0
}

@Component
export struct CollectionTree {
  @StorageLink('themeFontPrimary') fontPrimary: string = ''
  @StorageLink('themeFontTertiary') fontTertiary: string = ''
  @StorageLink('themeFontAccent') fontAccent: string = ''
  @StorageLink('themeFontSecondary') fontSecondary: string = ''
  @StorageLink('themeFontOnBrand') fontOnBrand: string = ''
  @StorageLink('themeBrandPrimary') brandPrimary: string = ''
  @StorageLink('themeRowSelected') rowSelected: string = ''
  @StorageLink('themeTransparent') transparent: string = ''
  @StorageLink('themeComponentBackground') componentBackground: string = ''
  @StorageLink('themeFontError') fontError: string = ''
  @StorageLink('themeErrorBackground') errorBackground: string = ''
  @StorageLink('themeButtonSecondaryBg') buttonSecondaryBg: string = ''
  @StorageLink('themeDialogBackground') dialogBackground: string = ''
  @StorageLink('themeHoverOverlay') hoverOverlay: string = ''
  @StorageLink('themeSidebarBackground') sidebarBackground: string = ''
  onExportCollectionCitations: (collectionId: number) => void = () => {}
  onUploadPdfToCollection: (collectionId: number) => void = () => {}
  onEmptyTrash: () => void = () => {}
  onOpenSettings: () => void = () => {}
  @State collections: Array<Collection> = []
  @State feeds: Array<RssFeed> = []
  @State websites: Array<Website> = []
  @State selectedId: string = ''
  @State expandedIds: string[] = []
  @State cachedVisibleNodes: VisibleNode[] = []
  @State refreshingFeedId: number = 0
  @State isRefreshingAll: boolean = false
  @State menuFeedId: number = 0
  @State editingNodeId: string = ''
  @State editingInput: string = ''
  // When an inline edit is confirmed, these hold the new name temporarily
  // so that getNodeDisplayName() returns it immediately, before the asyncs
  // DB reload finishes and updates cachedVisibleNodes.
  @State pendingRenameNodeId: string = ''
  @State pendingRenameName: string = ''
  // ---- Drag-sort session state (same-level reordering of user collections) ----
  // Node id of the user collection currently being dragged ('' = idle).
  @State dragNodeId: string = ''
  // Label shown inside the drag ghost while dragging.
  @State dragPreviewName: string = ''
  // Node id of the row whose top edge renders the 2px insertion indicator.
  @State dragIndicatorTopNodeId: string = ''
  // Node id of the row whose bottom edge renders the 2px insertion indicator
  // (used when the drop lands after the last visible row).
  @State dragIndicatorBottomNodeId: string = ''
  @StorageLink('prefsReady') @Watch('onPrefsReady') prefsReady: number = 0
  @StorageLink('selectedNodeVersion') @Watch('onSelectedNodeVersionChanged') selectedNodeVersion: number = 0
  @State deleteAnimActive: boolean = false
  @State deleteAnimX: number = 0
  @State deleteAnimY: number = 0
  @State deleteAnimKey: number = 0
  private editingOldName: string = ''
  private prefsInitialized: boolean = false
  private confirmInlineEditGuard: boolean = false
  @State menuColId: number = 0
  @State contextMenuType: string = ''
  @State menuWebsiteId: number = 0
  @StorageLink('selectedFeedId') selectedFeedId: number = 0
  @StorageLink('feedDataVersion') @Watch('onFeedDataVersionChanged') feedDataVersion: number = 0
  @StorageLink('newlyAddedFeedId') newlyAddedFeedId: number = 0
  @StorageLink('feedUnreadCounts') feedUnreadCounts: Record<string, number> = {}
  @StorageLink('localDataVersion') @Watch('onLocalDataVersionChanged') localDataVersion: number = 0
  @StorageLink('websiteDataVersion') @Watch('onWebsiteDataVersionChanged') websiteDataVersion: number = 0
  @StorageLink('addFeedResultId') @Watch('onAddFeedResult') addFeedResultId: number = 0
  @StorageLink('addWebsiteResult') @Watch('onAddWebsiteResult') addWebsiteResult: string = ''
  @StorageProp('currentColorMode') currentColorMode: number = 1

  private leftWidth: number = 260
  private editingFeedId: number = 0
  private collectionsByParent: Map<number, Array<Collection>> = new Map<number, Array<Collection>>()
  private expandedIdSet: Set<string> = new Set<string>()
  private editFeedController: CustomDialogController = new CustomDialogController({
    builder: EditFeedDialog({
      getFeedId: (): number => this.editingFeedId,
      onFeedUpdated: (): void => {
        this.loadFeeds()
        this.feedDataVersion++
        for (let i: number = 0; i < this.feeds.length; i++) {
          if (this.feeds[i].id === this.editingFeedId) {
            TabManager.updateTabLabel('feed_' + this.editingFeedId.toString(), this.feeds[i].title)
            break
          }
        }
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true
  })


  aboutToAppear(): void {
    hilog.info(DOMAIN, TAG, 'aboutToAppear')
    // Expanded/selected state is read in onPrefsReady once PreferencesUtil has initialized.
    // Use default expanded state until prefs are ready.
    this.expandedIds = [ROOT_MY_LIBRARY, ROOT_SUBSCRIPTIONS, ROOT_WEBSITES]
    this.rebuildExpandedIdSet()
    this.loadFeeds()
    this.loadCollections()
    this.loadWebsites()
    this.rebuildVisibleNodes()
  }

  private onPrefsReady(): void {
    if (this.prefsReady > 0 && !this.prefsInitialized) {
      this.prefsInitialized = true
      const savedExpanded: string[] = PreferencesUtil.getExpandedIds()
      this.expandedIds = savedExpanded.length > 0 ? savedExpanded :
        [ROOT_MY_LIBRARY, ROOT_SUBSCRIPTIONS, ROOT_WEBSITES]
      this.rebuildExpandedIdSet()
      this.rebuildVisibleNodes()
      // Do NOT restore selectedId from prefs here. The selected node must
      // stay in sync with the active workspace tab. TabManager.init() runs
      // asynchronously after prefs are ready; its callback sets the correct
      // selectedNodeId and bumps selectedNodeVersion, which triggers
      // onSelectedNodeVersionChanged to sync this.selectedId.
    }
  }

  private onSelectedNodeVersionChanged(): void {
    if (this.selectedNodeVersion > 0) {
      const nodeId: string = PreferencesUtil.getSelectedNodeId()
      if (nodeId.length > 0 && this.selectedId !== nodeId) {
        this.selectedId = nodeId
        if (this.isFeedNode(nodeId)) {
          this.selectedFeedId = this.parseFeedId(nodeId)
        }
      }
    }
    this.rebuildVisibleNodes()
  }

  private onFeedDataVersionChanged(): void {
    this.loadFeeds()
  }

  private onLocalDataVersionChanged(): void {
    this.loadCollections()
    this.rebuildVisibleNodes()
  }

  private onAddFeedResult(): void {
    if (this.addFeedResultId > 0) {
      this.onFeedAdded(this.addFeedResultId)
      this.addFeedResultId = 0
    }
  }

  private onAddWebsiteResult(): void {
    if (this.addWebsiteResult.length > 0) {
      try {
        const parsed: Record<string, string> = JSON.parse(this.addWebsiteResult) as Record<string, string>
        const siteId: number = parseInt(parsed['id'] ?? '0', 10)
        const name: string = parsed['name'] ?? ''
        const url: string = parsed['url'] ?? ''
        if (siteId > 0) {
          this.loadWebsites()
          if (!this.isExpanded(ROOT_WEBSITES)) {
            this.toggleExpand(ROOT_WEBSITES)
          }
          this.selectedId = 'site_' + siteId.toString()
          PreferencesUtil.setSelectedNodeId(this.selectedId)
          TabManager.openTab(WorkspaceTab.website(siteId, name, url))
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG, `parse addWebsiteResult failed: ${e}`)
      }
      this.addWebsiteResult = ''
    }
  }

  private onWebsiteDataVersionChanged(): void {
    this.loadWebsites()
    this.rebuildVisibleNodes()
  }

  private async loadFeeds(): Promise<void> {
    try {
      this.feeds = await DBHelper.queryAllFeeds()
      AppStorage.setOrCreate('feedCount', this.feeds.length)
      // Use batch query instead of N+1 individual queries
      this.feedUnreadCounts = await DBHelper.queryAllUnreadCounts()
      this.rebuildVisibleNodes()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadFeeds failed: ${(e as Error).message}`)
    }
  }

  private async loadCollections(): Promise<void> {
    try {
      this.collections = await DBHelper.queryAllCollections()
      this.rebuildCollectionIndex()
      this.rebuildVisibleNodes()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadCollections failed: ${(e as Error).message}`)
    }
  }

  private async loadWebsites(): Promise<void> {
    try {
      this.websites = await DBHelper.queryAllWebsites()
      this.rebuildVisibleNodes()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadWebsites failed: ${(e as Error).message}`)
    }
  }

  private isWebsiteNode(id: string): boolean {
    return id.startsWith('site_')
  }

  private parseWebsiteId(id: string): number {
    const parts: string[] = id.split('_')
    if (parts.length >= 2) {
      return parseInt(parts[1])
    }
    return 0
  }

  private getCollectionNodes(parentId: string): TreeNode[] {
    const results: TreeNode[] = []
    const dbParentId: number = parentId === ROOT_MY_LIBRARY ? 0 : this.parseColId(parentId)
    const indexed: Array<Collection> | undefined = this.collectionsByParent.get(dbParentId)
    if (indexed === undefined) {
      return results
    }
    for (let i: number = 0; i < indexed.length; i++) {
      const col: Collection = indexed[i]
      results.push(TreeNode.of(
        'col_' + col.id.toString(),
        col.name,
        $r('sys.symbol.folder'),
        parentId,
        0
      ))
    }
    return results
  }

  private rebuildCollectionIndex(): void {
    const next: Map<number, Array<Collection>> = new Map<number, Array<Collection>>()
    for (let i: number = 0; i < this.collections.length; i++) {
      const collection: Collection = this.collections[i]
      let children: Array<Collection> | undefined = next.get(collection.parentId)
      if (children === undefined) {
        children = []
        next.set(collection.parentId, children)
      }
      children.push(collection)
    }
    this.collectionsByParent = next
  }

  private rebuildExpandedIdSet(): void {
    const next: Set<string> = new Set<string>()
    for (let i: number = 0; i < this.expandedIds.length; i++) {
      next.add(this.expandedIds[i])
    }
    this.expandedIdSet = next
  }

  private getChildren(parentId: string): TreeNode[] {
    const result: TreeNode[] = []
    if (parentId === '') {
      result.push(TreeNode.of(ROOT_MY_LIBRARY, 'My Library', $r('sys.symbol.book'), '', 0))
      result.push(TreeNode.of(ROOT_SUBSCRIPTIONS, 'Subscriptions', $r('sys.symbol.doc_text'), '', 0))
      result.push(TreeNode.of(ROOT_WEBSITES, 'Websites', $r('sys.symbol.doc_text'), '', 0))
      return result
    }
    if (parentId === ROOT_MY_LIBRARY) {
      // Fixed library order: recent first, user/imported categories in the
      // middle, then the utility destinations at the bottom.
      result.push(TreeNode.of(COL_READING, 'Recently Read', $r('sys.symbol.book'), ROOT_MY_LIBRARY, 0))
      result.push(TreeNode.of(COL_RECENT, 'Recently Added', $r('sys.symbol.clock'), ROOT_MY_LIBRARY, 0))
      const cols: TreeNode[] = this.getCollectionNodes(parentId)
      for (let i: number = 0; i < cols.length; i++) {
        result.push(cols[i])
      }
      result.push(TreeNode.of(COL_UNFILED, 'Unfiled', $r('sys.symbol.folder'), ROOT_MY_LIBRARY, 0))
      result.push(TreeNode.of(COL_TRASH, 'Trash', $r('sys.symbol.trash'), ROOT_MY_LIBRARY, 0))
      return result
    }
    if (parentId === ROOT_SUBSCRIPTIONS) {
      for (let i: number = 0; i < this.feeds.length; i++) {
        const feed: RssFeed = this.feeds[i]
        result.push(TreeNode.of(
          'feed_' + feed.id.toString(),
          feed.title.length > 0 ? feed.title : feed.url,
          $r('sys.symbol.doc_text'),
          ROOT_SUBSCRIPTIONS,
          0
        ))
      }
      return result
    }
    if (parentId === ROOT_WEBSITES) {
      for (let i: number = 0; i < this.websites.length; i++) {
        const site: Website = this.websites[i]
        result.push(TreeNode.of(
          'site_' + site.id.toString(),
          site.name,
          $r('sys.symbol.doc_text'),
          ROOT_WEBSITES,
          0
        ))
      }
      return result
    }
    if (this.isColNode(parentId)) {
      const subCols: TreeNode[] = this.getCollectionNodes(parentId)
      for (let i: number = 0; i < subCols.length; i++) {
        result.push(subCols[i])
      }
      return result
    }
    return result
  }

  private isExpanded(id: string): boolean {
    return this.expandedIdSet.has(id)
  }

  private toggleExpand(id: string): void {
    const newExpanded: string[] = []
    let found: boolean = false
    for (let i: number = 0; i < this.expandedIds.length; i++) {
      if (this.expandedIds[i] === id) {
        found = true
      } else {
        newExpanded.push(this.expandedIds[i])
      }
    }
    if (!found) {
      newExpanded.push(id)
    }
    this.expandedIds = newExpanded
    this.rebuildExpandedIdSet()
    PreferencesUtil.setExpandedIds(newExpanded)
    this.rebuildVisibleNodes()
  }

  private buildVisibleNodes(): VisibleNode[] {
    const result: VisibleNode[] = []
    const roots: TreeNode[] = this.getChildren('')
    const pending: Array<TreeTraversalEntry> = []
    for (let i: number = roots.length - 1; i >= 0; i--) {
      const rootEntry: TreeTraversalEntry = new TreeTraversalEntry()
      rootEntry.node = roots[i]
      rootEntry.depth = 0
      pending.push(rootEntry)
    }
    const visited: Set<string> = new Set<string>()
    while (pending.length > 0) {
      const entry: TreeTraversalEntry | undefined = pending.pop()
      if (entry === undefined || visited.has(entry.node.id)) {
        continue
      }
      visited.add(entry.node.id)
      result.push(VisibleNode.of(entry.node, entry.depth))
      if (!this.isExpanded(entry.node.id)) {
        continue
      }
      const children: Array<TreeNode> = this.getChildren(entry.node.id)
      for (let i: number = children.length - 1; i >= 0; i--) {
        const childEntry: TreeTraversalEntry = new TreeTraversalEntry()
        childEntry.node = children[i]
        childEntry.depth = entry.depth + 1
        pending.push(childEntry)
      }
    }
    return result
  }

  /** Rebuild and cache the visible nodes list. Call this when the tree
   *  structure changes (expand/collapse, data reload, selection change). */
  private rebuildVisibleNodes(): void {
    this.cachedVisibleNodes = this.buildVisibleNodes()
  }

  // ---- Drag-sort: user collections, same parent level only (RD-001/RD-002) ----

  private findCollectionByColId(colId: number): Collection | null {
    for (let i: number = 0; i < this.collections.length; i++) {
      if (this.collections[i].id === colId) {
        return this.collections[i]
      }
    }
    return null
  }

  private findCollectionByNodeId(nodeId: string): Collection | null {
    if (!this.isColNode(nodeId)) {
      return null
    }
    return this.findCollectionByColId(this.parseColId(nodeId))
  }

  private findVisibleIndexByNodeId(nodeId: string): number {
    for (let i: number = 0; i < this.cachedVisibleNodes.length; i++) {
      if (this.cachedVisibleNodes[i].node.id === nodeId) {
        return i
      }
    }
    return -1
  }

  /** True when the visible row at visIdx is a user collection whose DB parentId equals dbParentId. */
  private isVisibleColSibling(visIdx: number, dbParentId: number): boolean {
    if (visIdx < 0 || visIdx >= this.cachedVisibleNodes.length) {
      return false
    }
    const col: Collection | null = this.findCollectionByNodeId(this.cachedVisibleNodes[visIdx].node.id)
    return col !== null && col.parentId === dbParentId
  }

  /**
   * Whether dropping the dragged collection at visible insertion position
   * insertIndex keeps it inside its own sibling group (RD-002). The insertion
   * point must be anchored by nodes of the same DB parent: either between two
   * sibling rows, or at the start/end edge of the sibling run. Fixed virtual
   * items, root nodes, feed/site rows and rows inside an expanded sibling's
   * subtree never anchor a valid insertion.
   */
  private isInsertPositionValid(insertIndex: number): boolean {
    if (this.dragNodeId.length === 0) {
      return false
    }
    const count: number = this.cachedVisibleNodes.length
    if (insertIndex < 0 || insertIndex > count) {
      return false
    }
    const dragged: Collection | null = this.findCollectionByNodeId(this.dragNodeId)
    if (dragged === null) {
      return false
    }
    const srcVisIdx: number = this.findVisibleIndexByNodeId(this.dragNodeId)
    if (srcVisIdx < 0) {
      return false
    }
    const sibDepth: number = this.cachedVisibleNodes[srcVisIdx].depth
    const prevIsSib: boolean = this.isVisibleColSibling(insertIndex - 1, dragged.parentId)
    const nextIsSib: boolean = this.isVisibleColSibling(insertIndex, dragged.parentId)
    if (prevIsSib && nextIsSib) {
      return true
    }
    if (prevIsSib) {
      // "After the previous sibling": invalid only when the insertion point
      // would open inside that sibling's expanded subtree (a deeper row follows).
      if (insertIndex >= count) {
        return true
      }
      return this.cachedVisibleNodes[insertIndex].depth <= sibDepth
    }
    if (nextIsSib) {
      // "Before the next sibling": structurally well-defined in every case.
      return true
    }
    return false
  }

  /** Keep the insertion indicator in sync while the dragged row moves over the list. */
  private updateDragIndicator(insertIndex: number): void {
    if (this.dragNodeId.length === 0) {
      return
    }
    this.dragIndicatorTopNodeId = ''
    this.dragIndicatorBottomNodeId = ''
    if (!this.isInsertPositionValid(insertIndex)) {
      return
    }
    const count: number = this.cachedVisibleNodes.length
    if (insertIndex < count) {
      this.dragIndicatorTopNodeId = this.cachedVisibleNodes[insertIndex].node.id
    } else {
      // Drop position after the last visible row: draw the line under it.
      this.dragIndicatorBottomNodeId = count > 0 ? this.cachedVisibleNodes[count - 1].node.id : ''
    }
  }

  private clearDragIndicator(): void {
    this.dragIndicatorTopNodeId = ''
    this.dragIndicatorBottomNodeId = ''
  }

  private clearDragState(): void {
    this.dragNodeId = ''
    this.dragPreviewName = ''
    this.clearDragIndicator()
  }

  /**
   * Start a drag-sort session for the visible row at itemIndex. Returns true
   * when the row is a draggable user-collection row and the session started.
   * Non-collection rows (fixed virtual items, roots, feeds, sites) are refused;
   * in practice they never start a drag because only col_* rows set draggable.
   */
  private beginItemDrag(itemIndex: number): boolean {
    this.clearDragState()
    if (itemIndex < 0 || itemIndex >= this.cachedVisibleNodes.length) {
      hilog.warn(DOMAIN, TAG, `beginItemDrag: index out of range: ${itemIndex}`)
      return false
    }
    const nodeId: string = this.cachedVisibleNodes[itemIndex].node.id
    if (!this.isColNode(nodeId)) {
      hilog.info(DOMAIN, TAG, `beginItemDrag: rejected non-draggable node: ${nodeId}`)
      return false
    }
    const col: Collection | null = this.findCollectionByNodeId(nodeId)
    if (col === null) {
      hilog.warn(DOMAIN, TAG, `beginItemDrag: collection missing for node: ${nodeId}`)
      return false
    }
    this.dragNodeId = nodeId
    this.dragPreviewName = col.name
    hilog.info(DOMAIN, TAG, `drag start: node=${nodeId}, index=${itemIndex}`)
    return true
  }

  /**
   * Commit (or reject) a drag-sort drop. Validation per RD-002: the insertion
   * point must land inside the dragged collection's own DB-parent sibling
   * group; fixed items, roots, feed/site rows, cross-level targets, failed
   * drops and drop-back-to-original-position are all no-ops that only clean
   * up the session state.
   */
  private handleItemDrop(itemIndex: number, insertIndex: number, isSuccess: boolean): void {
    if (this.dragNodeId.length === 0) {
      return
    }
    if (!isSuccess) {
      hilog.info(DOMAIN, TAG,
        `drop rejected: not successful (from=${itemIndex}, insertIndex=${insertIndex})`)
      this.clearDragState()
      return
    }
    if (!this.isInsertPositionValid(insertIndex)) {
      hilog.info(DOMAIN, TAG,
        `drop rejected: invalid insertion position ${insertIndex} for ${this.dragNodeId}`)
      this.clearDragState()
      return
    }
    const dragged: Collection | null = this.findCollectionByNodeId(this.dragNodeId)
    if (dragged === null) {
      hilog.warn(DOMAIN, TAG, 'drop rejected: dragged collection vanished')
      this.clearDragState()
      return
    }
    const srcVisIdx: number = this.findVisibleIndexByNodeId(this.dragNodeId)
    if (srcVisIdx < 0) {
      hilog.warn(DOMAIN, TAG, 'drop rejected: dragged row no longer visible')
      this.clearDragState()
      return
    }
    // Visible indices of the sibling run, in order. The dragged row is visible,
    // so its parent is expanded and every sibling is part of the run.
    const sibVisIndices: Array<number> = []
    for (let i: number = 0; i < this.cachedVisibleNodes.length; i++) {
      if (this.isVisibleColSibling(i, dragged.parentId)) {
        sibVisIndices.push(i)
      }
    }
    const srcGroupPos: number = sibVisIndices.indexOf(srcVisIdx)
    if (srcGroupPos < 0) {
      hilog.warn(DOMAIN, TAG, 'drop rejected: source not in sibling group')
      this.clearDragState()
      return
    }
    if (sibVisIndices.length <= 1) {
      // Single sibling: nothing to reorder.
      hilog.info(DOMAIN, TAG, 'drop no-op: single sibling in group')
      this.clearDragState()
      return
    }
    // Anchor the insertion either on the sibling that follows the gap
    // ("before next") or on the one that precedes it ("after previous").
    const nextIsSib: boolean = this.isVisibleColSibling(insertIndex, dragged.parentId)
    const anchorVisIdx: number = nextIsSib ? insertIndex : insertIndex - 1
    const anchorGroupPos: number = sibVisIndices.indexOf(anchorVisIdx)
    if (anchorGroupPos < 0) {
      hilog.warn(DOMAIN, TAG, `drop rejected: anchor not in sibling group (visIdx=${anchorVisIdx})`)
      this.clearDragState()
      return
    }
    let targetGroupPos: number = nextIsSib ? anchorGroupPos : anchorGroupPos + 1
    if (targetGroupPos > srcGroupPos) {
      // The dragged row leaves its old slot first, shifting the target by one.
      targetGroupPos -= 1
    }
    if (targetGroupPos === srcGroupPos) {
      hilog.info(DOMAIN, TAG,
        `drop no-op: same position (target=${targetGroupPos}, source=${srcGroupPos})`)
      this.clearDragState()
      return
    }
    this.commitCollectionReorder(dragged, targetGroupPos)
    this.clearDragState()
  }

  /**
   * Apply the reorder in memory, recompute compact sort orders for the
   * affected sibling group and persist the changed rows (RD-003/RD-006).
   * The UI updates from memory immediately; persistence is best-effort and a
   * failure never rolls the visible order back (the next DB load re-syncs).
   */
  private commitCollectionReorder(dragged: Collection, targetGroupPos: number): void {
    const siblings: Array<Collection> | undefined = this.collectionsByParent.get(dragged.parentId)
    if (siblings === undefined) {
      hilog.warn(DOMAIN, TAG,
        `commitCollectionReorder: no sibling group for parent=${dragged.parentId}`)
      return
    }
    // New sibling order: remove the dragged collection, reinsert at the target.
    const newOrder: Array<Collection> = []
    for (let i: number = 0; i < siblings.length; i++) {
      if (siblings[i].id !== dragged.id) {
        newOrder.push(siblings[i])
      }
    }
    if (targetGroupPos < 0 || targetGroupPos > newOrder.length) {
      hilog.warn(DOMAIN, TAG,
        `commitCollectionReorder: target out of range: ${targetGroupPos}`)
      return
    }
    newOrder.splice(targetGroupPos, 0, dragged)
    // Write the new relative order back into the global collections array:
    // the sibling members keep their global slots, only their sequence changes.
    let cursor: number = 0
    for (let i: number = 0; i < this.collections.length; i++) {
      if (this.collections[i].parentId === dragged.parentId) {
        if (cursor < newOrder.length) {
          this.collections[i] = newOrder[cursor]
          cursor++
        }
      }
    }
    this.rebuildCollectionIndex()
    this.rebuildVisibleNodes()
    // Compact sortOrder 0..n-1 across the sibling group; collect only the rows
    // whose value actually changed (typically 2-10 rows per drop).
    const updates: Array<CollectionSortUpdate> = []
    for (let i: number = 0; i < newOrder.length; i++) {
      const col: Collection = newOrder[i]
      if (col.sortOrder !== i) {
        col.sortOrder = i
        const update: CollectionSortUpdate = new CollectionSortUpdate()
        update.id = col.id
        update.sortOrder = i
        updates.push(update)
      }
    }
    hilog.info(DOMAIN, TAG,
      `reorder committed: collection=${dragged.id}, parent=${dragged.parentId}, ` +
        `target=${targetGroupPos}, rows to persist=${updates.length}`)
    this.persistSortOrderUpdates(updates)
  }

  private async persistSortOrderUpdates(updates: Array<CollectionSortUpdate>): Promise<void> {
    if (updates.length === 0) {
      return
    }
    try {
      await DBHelper.updateCollectionSortOrders(updates)
      hilog.info(DOMAIN, TAG, `persisted ${updates.length} collection sortOrder rows`)
      // Re-sync the tree from the DB through the existing refresh mechanism.
      await this.loadCollections()
    } catch (e) {
      // Keep the in-memory order; the next natural DB load re-syncs (RD-006).
      hilog.error(DOMAIN, TAG, `persist collection sort orders failed: ${(e as Error).message}`)
    }
  }

  /** sortOrder for a new collection appended at the end of the given parent's sibling group. */
  private getNextSiblingSortOrder(parentId: number): number {
    const siblings: Array<Collection> | undefined = this.collectionsByParent.get(parentId)
    if (siblings === undefined || siblings.length === 0) {
      return 0
    }
    let maxSortOrder: number = 0
    for (let i: number = 0; i < siblings.length; i++) {
      if (siblings[i].sortOrder > maxSortOrder) {
        maxSortOrder = siblings[i].sortOrder
      }
    }
    return maxSortOrder + 1
  }

  // ---- Context-menu move up/down (collection-menu-reorder, RD-001/RD-002) ----

  /** Index of the collection with colId inside its parent's sibling group,
   *  or -1 when the collection or its sibling group cannot be resolved. */
  private getSiblingGroupIndex(colId: number): number {
    const col: Collection | null = this.findCollectionByColId(colId)
    if (col === null) {
      return -1
    }
    const siblings: Array<Collection> | undefined = this.collectionsByParent.get(col.parentId)
    if (siblings === undefined) {
      return -1
    }
    for (let i: number = 0; i < siblings.length; i++) {
      if (siblings[i].id === colId) {
        return i
      }
    }
    return -1
  }

  /** Move the menu-targeted collection up one slot inside its sibling group
   *  (reuses the drag-sort reorder + persistence channel). */
  private moveCollectionUp(menuColId: number): void {
    const col: Collection | null = this.findCollectionByColId(menuColId)
    if (col === null) {
      hilog.warn(DOMAIN, TAG, `moveCollectionUp: invalid menuColId: ${menuColId}`)
      return
    }
    const index: number = this.getSiblingGroupIndex(menuColId)
    if (index <= 0) {
      hilog.info(DOMAIN, TAG,
        `moveCollectionUp: rejected at boundary, collection=${menuColId}, index=${index}`)
      return
    }
    hilog.info(DOMAIN, TAG,
      `menu move up: collection=${menuColId}, index ${index} -> ${index - 1}`)
    this.commitCollectionReorder(col, index - 1)
  }

  /** Move the menu-targeted collection down one slot inside its sibling group
   *  (reuses the drag-sort reorder + persistence channel). */
  private moveCollectionDown(menuColId: number): void {
    const col: Collection | null = this.findCollectionByColId(menuColId)
    if (col === null) {
      hilog.warn(DOMAIN, TAG, `moveCollectionDown: invalid menuColId: ${menuColId}`)
      return
    }
    const siblings: Array<Collection> | undefined = this.collectionsByParent.get(col.parentId)
    if (siblings === undefined) {
      hilog.warn(DOMAIN, TAG, `moveCollectionDown: no sibling group, collection=${menuColId}`)
      return
    }
    const index: number = this.getSiblingGroupIndex(menuColId)
    if (index < 0 || index >= siblings.length - 1) {
      hilog.info(DOMAIN, TAG,
        `moveCollectionDown: rejected at boundary, collection=${menuColId}, index=${index}`)
      return
    }
    hilog.info(DOMAIN, TAG,
      `menu move down: collection=${menuColId}, index ${index} -> ${index + 1}`)
    this.commitCollectionReorder(col, index + 1)
  }

  /** Whether the "Move Up" menu entry should render for the menu-targeted
   *  collection: it must have an older sibling in its group (index > 0).
   *  Invalid/unresolvable menuColId yields false (RD-002). */
  private canMoveCollectionUp(menuColId: number): boolean {
    return this.getSiblingGroupIndex(menuColId) > 0
  }

  /** Whether the "Move Down" menu entry should render for the menu-targeted
   *  collection: it must have a younger sibling in its group
   *  (index < group length - 1). Invalid/unresolvable menuColId yields
   *  false (RD-002). */
  private canMoveCollectionDown(menuColId: number): boolean {
    const col: Collection | null = this.findCollectionByColId(menuColId)
    if (col === null) {
      return false
    }
    const siblings: Array<Collection> | undefined = this.collectionsByParent.get(col.parentId)
    if (siblings === undefined) {
      return false
    }
    const index: number = this.getSiblingGroupIndex(menuColId)
    return index >= 0 && index < siblings.length - 1
  }

  private hasChildren(id: string): boolean {
    // Check if a node has children without building the full child array.
    if (id === '') return true // root always has children
    if (id === ROOT_MY_LIBRARY || id === ROOT_SUBSCRIPTIONS || id === ROOT_WEBSITES) return true
    if (id === COL_UNFILED || id === COL_READING || id === COL_RECENT || id === COL_TRASH) return false
    if (this.isColNode(id)) {
      const colId: number = this.parseColId(id)
      const children: Array<Collection> | undefined = this.collectionsByParent.get(colId)
      return children !== undefined && children.length > 0
    }
    if (this.isFeedNode(id)) return false
    if (this.isWebsiteNode(id)) return false
    return false
  }

  private isFeedNode(id: string): boolean {
    return id.startsWith('feed_')
  }

  /** Map a tree node id to an animation-friendly .id() for componentUtils. */
  private getAnimNodeId(id: string): string {
    if (this.isColNode(id)) {
      return 'col_node_' + this.parseColId(id).toString()
    }
    if (this.isFeedNode(id)) {
      return 'feed_node_' + this.parseFeedId(id).toString()
    }
    if (this.isWebsiteNode(id)) {
      return 'website_node_' + this.parseWebsiteId(id).toString()
    }
    // Virtual/root nodes — no animation needed, but still provide a stable id
    return id
  }

  private isColNode(id: string): boolean {
    if (id === COL_UNFILED || id === COL_READING || id === COL_RECENT || id === COL_TRASH) {
      return false
    }
    return id.startsWith('col_')
  }

  private isVirtualLibNode(id: string): boolean {
    return id === COL_UNFILED || id === COL_READING || id === COL_RECENT || id === COL_TRASH
  }

  private nodeHasContextMenu(id: string): boolean {
    return this.isFeedNode(id) || this.isColNode(id) || this.isWebsiteNode(id) || id === ROOT_MY_LIBRARY || id === ROOT_SUBSCRIPTIONS || id === ROOT_WEBSITES || id === COL_TRASH
  }

  private updateContextMenuType(nodeId: string): void {
    if (this.isFeedNode(nodeId)) {
      this.contextMenuType = 'feed'
      this.menuFeedId = this.parseFeedId(nodeId)
    } else if (this.isColNode(nodeId)) {
      this.contextMenuType = 'col'
      this.menuColId = this.parseColId(nodeId)
    } else if (this.isWebsiteNode(nodeId)) {
      this.contextMenuType = 'website'
      this.menuWebsiteId = this.parseWebsiteId(nodeId)
    } else if (nodeId === ROOT_MY_LIBRARY) {
      this.contextMenuType = 'library'
    } else if (nodeId === ROOT_SUBSCRIPTIONS) {
      this.contextMenuType = 'subscriptions'
    } else if (nodeId === ROOT_WEBSITES) {
      this.contextMenuType = 'websites'
    } else if (nodeId === COL_TRASH) {
      this.contextMenuType = 'trash'
    } else {
      this.contextMenuType = ''
    }
  }

  private getNodeLabel(id: string): string {
    if (this.isFeedNode(id)) {
      const feedId: number = this.parseFeedId(id)
      for (let i = 0; i < this.feeds.length; i++) {
        if (this.feeds[i].id === feedId) {
          return this.feeds[i].title
        }
      }
      return ''
    }
    if (this.isColNode(id)) {
      const colId: number = this.parseColId(id)
      for (let i = 0; i < this.collections.length; i++) {
        if (this.collections[i].id === colId) {
          return this.collections[i].name
        }
      }
      return ''
    }
    if (this.isWebsiteNode(id)) {
      const siteId: number = this.parseWebsiteId(id)
      for (let i = 0; i < this.websites.length; i++) {
        if (this.websites[i].id === siteId) {
          return this.websites[i].name
        }
      }
      return ''
    }
    return id
  }

  private getNodeDisplayName(node: TreeNode): ResourceStr {
    if (node.id === ROOT_MY_LIBRARY) return $r('app.string.nav_my_library')
    if (node.id === ROOT_SUBSCRIPTIONS) return $r('app.string.nav_subscriptions')
    if (node.id === ROOT_WEBSITES) return $r('app.string.nav_websites')
    if (node.id === COL_READING) return $r('app.string.nav_recently_read')
    if (node.id === COL_RECENT) return $r('app.string.nav_recently_added')
    if (node.id === COL_UNFILED) return $r('app.string.nav_unfiled')
    if (node.id === COL_TRASH) return $r('app.string.nav_trash')
    // If this node was just renamed and the DB reload hasn't completed yet,
    // return the pending new name so the sidebar updates immediately.
    if (node.id === this.pendingRenameNodeId && this.pendingRenameName.length > 0) {
      return this.pendingRenameName
    }
    return node.name
  }

  /** Display label for the two counted section headers: "Subscriptions (N)"
   *  / "Websites (M)". The count is derived from the component's own data
   *  sources (this.feeds / this.websites, both @State) so add/delete/cloud
   *  sync reloads refresh it automatically; count 0 is still shown. Only the
   *  display Text path uses this — the inline-editing branch keeps showing
   *  the raw name. */
  private getHeaderDisplayLabel(node: TreeNode): ResourceStr {
    if (node.id === ROOT_SUBSCRIPTIONS) {
      const label: string = I18nUtil.getString(this.getUIContext().getHostContext() as Context,
        $r('app.string.nav_subscriptions').id)
      return `${label} (${this.feeds.length})`
    }
    if (node.id === ROOT_WEBSITES) {
      const label: string = I18nUtil.getString(this.getUIContext().getHostContext() as Context,
        $r('app.string.nav_websites').id)
      return `${label} (${this.websites.length})`
    }
    return this.getNodeDisplayName(node)
  }

  private isLibraryNode(id: string): boolean {
    return id === ROOT_MY_LIBRARY || this.isColNode(id) || this.isVirtualLibNode(id)
  }

  private getUnreadCount(nodeId: string): number {
    return this.feedUnreadCounts[nodeId] ?? 0
  }

  private parseFeedId(id: string): number {
    const parts: string[] = id.split('_')
    if (parts.length >= 2) {
      return parseInt(parts[1])
    }
    return 0
  }

  private parseColId(id: string): number {
    const parts: string[] = id.split('_')
    if (parts.length >= 2) {
      return parseInt(parts[1])
    }
    return 0
  }

  private findFeedById(feedId: number): RssFeed | null {
    for (let i: number = 0; i < this.feeds.length; i++) {
      if (this.feeds[i].id === feedId) {
        return this.feeds[i]
      }
    }
    return null
  }

  build() {
    Stack() {
      Column() {
        Row() {
          Text($r('app.string.nav_library'))
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.fontPrimary)
            .layoutWeight(1)
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(17)
            .fontColor([this.fontTertiary])
            .padding(5)
            .borderRadius(6)
            .rotate({ angle: this.isRefreshingAll ? 360 : 0 })
            .animation({ duration: 600, curve: Curve.EaseInOut, iterations: this.isRefreshingAll ? -1 : 0 })
            .enabled(!this.isRefreshingAll)
            .bindTips($r('app.string.tip_refresh_all'))
            .accessibilityText($r('app.string.tip_refresh_all'))
            .onClick(() => {
              this.refreshAll()
            })

          SymbolGlyph($r('sys.symbol.gearshape'))
            .fontSize(17)
            .fontColor([this.fontTertiary])
            .padding(5)
            .borderRadius(6)
            .bindTips($r('app.string.tip_settings'))
            .accessibilityText($r('app.string.tip_settings'))
            .onClick(() => {
              this.onOpenSettings()
            })
        }
        .width('100%')
        .height(36)
        .padding({ left: 12, right: 12 })
        .alignItems(VerticalAlign.Center)

        List({ space: 2 }) {
          ForEach(this.cachedVisibleNodes, (vn: VisibleNode) => {
            ListItem() {
              Row() {
                Row()
                  .width(vn.depth * 20)

                if (this.hasChildren(vn.node.id)) {
                  Row({ space: 0 }) {
                    SymbolGlyph(this.isExpanded(vn.node.id) ? $r('sys.symbol.chevron_down') : $r('sys.symbol.chevron_right'))
                      .width(12)
                      .fontSize(14)
                      .fontColor([this.fontPrimary])
                  }
                  .padding({ left: 4, right: 8, top: 8, bottom: 8 })
                  .margin({ right: 2 })
                  .bindTips($r('app.string.tip_expand_collapse'))
                  .accessibilityText($r('app.string.tip_expand_collapse'))
                  .onClick(() => {
                    this.toggleExpand(vn.node.id)
                  })
                } else {
                  Row()
                    .width(26)
                    .margin({ right: 2 })
                }

                SymbolGlyph(vn.node.icon)
                  .fontSize(16)
                  .fontColor([vn.node.id === ROOT_MY_LIBRARY ? this.fontAccent : this.fontSecondary])
                  .margin({ right: 6 })

                if (this.editingNodeId === vn.node.id) {
                  TextInput({ text: this.editingInput })
                    .fontSize(14)
                    .fontColor(this.fontPrimary)
                    .layoutWeight(1)
                    .height(24)
                    .padding({ left: 4, right: 4, top: 2, bottom: 2 })
                    .backgroundColor(this.componentBackground)
                    .border({ width: 1, color: this.brandPrimary, radius: 4 })
                    .onChange((value: string) => {
                      this.editingInput = value
                    })
                    .onSubmit(() => {
                      this.confirmInlineEdit()
                    })
                    .onBlur(() => {
                      this.confirmInlineEdit()
                    })
                } else {
                  Text(this.getHeaderDisplayLabel(vn.node))
                    .fontSize(14)
                    .fontColor(this.selectedId === vn.node.id ? this.fontAccent : this.fontPrimary)
                    .fontWeight(this.selectedId === vn.node.id ? FontWeight.Medium : FontWeight.Normal)
                    .layoutWeight(1)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }

                if (this.isFeedNode(vn.node.id) && this.getUnreadCount(vn.node.id) > 0) {
                  Text(this.getUnreadCount(vn.node.id).toString())
                    .fontSize(11)
                    .fontColor(this.fontOnBrand)
                    .backgroundColor(this.brandPrimary)
                    .borderRadius(8)
                    .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                    .margin({ left: 4 })
                }

                if (vn.node.id === ROOT_SUBSCRIPTIONS) {
                  Text('+')
                    .fontSize(16)
                    .fontColor(this.fontSecondary)
                    .padding({ left: 4, right: 4, top: 2, bottom: 2 })
                    .bindTips($r('app.string.tip_add_feed'))
                    .accessibilityText($r('app.string.tip_add_feed'))
                    .onClick(() => {
                      AppStorage.setOrCreate('openAddFeedDialog', Date.now())
                      if (!this.isExpanded(ROOT_SUBSCRIPTIONS)) {
                        this.toggleExpand(ROOT_SUBSCRIPTIONS)
                      }
                    })
                }

                if (vn.node.id === ROOT_MY_LIBRARY) {
                  Text('+')
                    .fontSize(16)
                    .fontColor(this.fontSecondary)
                    .padding({ left: 4, right: 4, top: 2, bottom: 2 })
                    .bindTips($r('app.string.tip_add_collection'))
                    .accessibilityText($r('app.string.tip_add_collection'))
                    .onClick(() => {
                      this.addSubCollection(ROOT_MY_LIBRARY)
                    })
                }

                if (vn.node.id === ROOT_WEBSITES) {
                  Text('+')
                    .fontSize(16)
                    .fontColor(this.fontSecondary)
                    .padding({ left: 4, right: 4, top: 2, bottom: 2 })
                    .bindTips($r('app.string.tip_add_website'))
                    .accessibilityText($r('app.string.tip_add_website'))
                    .onClick(() => {
                      AppStorage.setOrCreate('openAddWebsite', Date.now())
                    })
                }

                if (this.isFeedNode(vn.node.id) && this.refreshingFeedId === this.parseFeedId(vn.node.id)) {
                  LoadingProgress()
                    .width(14)
                    .height(14)
                    .margin({ left: 4 })
                }
              }
              .id(this.getAnimNodeId(vn.node.id))
              .width('100%')
              .height(40)
              .padding({ left: 8, right: 8 })
              .alignItems(VerticalAlign.Center)
              .borderRadius(6)
              .backgroundColor(this.selectedId === vn.node.id ? this.rowSelected : this.transparent)
              // Drag-sort insertion indicator (RD-005): a 2px brand-colored
              // line on the target row's top edge (bottom edge when the drop
              // lands after the last visible row). Zero width = not drawn;
              // border width never affects the row height.
              .border({
                width: {
                  top: this.dragIndicatorTopNodeId === vn.node.id ? 2 : 0,
                  bottom: this.dragIndicatorBottomNodeId === vn.node.id ? 2 : 0
                },
                color: this.brandPrimary,
                radius: 6
              })
              .onClick(() => {
                this.handleNodeClick(vn.node.id)
              })
              .bindContextMenu(
                this.nodeContextMenuBuilder,
                ResponseType.RightClick,
                {
                  onAppear: () => {
                    this.updateContextMenuType(vn.node.id)
                  },
                  onDisappear: () => {
                    this.contextMenuType = ''
                  }
                }
              )
              .bindContextMenu(
                this.nodeContextMenuBuilder,
                ResponseType.LongPress,
                {
                  onAppear: () => {
                    this.updateContextMenuType(vn.node.id)
                  },
                  onDisappear: () => {
                    this.contextMenuType = ''
                  }
                }
              )
            }
            // Drag-sort: only user-collection rows can start a drag (RD-001);
            // fixed virtual items, roots, feeds and sites stay pinned.
            .draggable(this.isColNode(vn.node.id))
            .onDragEnd(() => {
              // Best-effort cleanup for cancelled drags (e.g. ESC) which do
              // not fire onItemDrop: never leave a stale insertion indicator.
              this.clearDragIndicator()
            })
          }, (vn: VisibleNode) => {
            // Include pendingRenameNodeId in the key so that when a rename
            // is confirmed, the key changes and ForEach re-creates the item
            // instead of reusing the old component that showed the old name.
            // The expand/collapse state must also be part of the key: with a
            // stable key ForEach reuses the row and never re-runs the builder,
            // so the chevron would not flip when the node expands.
            return vn.node.id +
              (vn.node.id === this.pendingRenameNodeId ? '_r' : '') +
              (this.isExpanded(vn.node.id) ? '_e' : '_c')
          })
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: 8, right: 8 })
        .onItemDragStart((event: ItemDragInfo, itemIndex: number) => {
          // Only user-collection rows are draggable (ListItem.draggable below);
          // beginItemDrag re-checks and refuses anything else.
          if (this.beginItemDrag(itemIndex)) {
            return this.dragPreviewBuilder(this.dragPreviewName)
          }
        })
        .onItemDragMove((event: ItemDragInfo, itemIndex: number, insertIndex: number) => {
          this.updateDragIndicator(insertIndex)
        })
        .onItemDragLeave((event: ItemDragInfo, itemIndex: number) => {
          this.clearDragIndicator()
        })
        .onItemDrop((event: ItemDragInfo, itemIndex: number, insertIndex: number, isSuccess: boolean) => {
          this.handleItemDrop(itemIndex, insertIndex, isSuccess)
        })
      }
      .width(this.leftWidth)
      .height('100%')
      .alignItems(HorizontalAlign.Start)
      .backgroundColor(this.sidebarBackground)
       .onClick(() => {
          if (this.editingNodeId.length > 0) {
            this.confirmInlineEdit()
          }
        })


      DeleteParticleAnimation({
        isActive: this.deleteAnimActive,
        positionX: this.deleteAnimX,
        positionY: this.deleteAnimY,
        animationKey: this.deleteAnimKey,
        onAnimationEnd: (): void => {
          this.deleteAnimActive = false
          this.deleteAnimKey++
        }
      })

    }
    .width(this.leftWidth)
    .height('100%')
    .alignContent(Alignment.Center)
    .id('collection_tree_root')
  }

  /** Ghost shown under the pointer while a user-collection row is dragged (RD-001). */
  @Builder
  dragPreviewBuilder(label: string) {
    Row({ space: 6 }) {
      SymbolGlyph($r('sys.symbol.folder'))
        .fontSize(16)
        .fontColor([this.fontSecondary])
      Text(label)
        .fontSize(14)
        .fontColor(this.fontPrimary)
        .maxLines(1)
    }
    .padding({ left: 10, right: 10, top: 6, bottom: 6 })
    .borderRadius(6)
    .backgroundColor(this.componentBackground)
  }

  @Builder
  nodeContextMenuBuilder() {
    Menu() {
      if (this.contextMenuType === 'feed') {
        MenuItem({ content: $r('app.string.ctx_refresh') })
          .onClick(() => {
            this.refreshFeed(this.menuFeedId)
          })
        MenuItem({ content: $r('app.string.ctx_edit_subscription') })
          .onClick(() => {
            this.showEditFeed(this.menuFeedId)
          })
        MenuItem({ content: $r('app.string.ctx_mark_all_read') })
          .onClick(() => {
            this.markAllRead(this.menuFeedId)
          })
        MenuItem({ content: $r('app.string.ctx_unsubscribe') })
          .onClick(() => {
            this.confirmDeleteFeed(this.menuFeedId)
          })
      } else if (this.contextMenuType === 'col') {
        MenuItem({ content: $r('app.string.ctx_upload_pdf_to_category') })
          .onClick(() => {
            this.onUploadPdfToCollection(this.menuColId)
          })
        MenuItem({ content: $r('app.string.ctx_add_subcategory') })
          .onClick(() => {
            this.addSubCollection('col_' + this.menuColId.toString())
          })
        MenuItem({ content: $r('app.string.ctx_rename') })
          .onClick(() => {
            this.renameCollection(this.menuColId)
          })
        if (this.canMoveCollectionUp(this.menuColId)) {
          MenuItem({ content: $r('app.string.ctx_move_up') })
            .onClick(() => {
              this.moveCollectionUp(this.menuColId)
            })
        }
        if (this.canMoveCollectionDown(this.menuColId)) {
          MenuItem({ content: $r('app.string.ctx_move_down') })
            .onClick(() => {
              this.moveCollectionDown(this.menuColId)
            })
        }
        MenuItem({ content: $r('app.string.ctx_export_collection_citation') })
          .onClick(() => {
            this.onExportCollectionCitations(this.menuColId)
          })
        MenuItem({ content: $r('app.string.ctx_delete_category') })
          .onClick(() => {
            this.confirmDeleteCollection(this.menuColId)
          })
      } else if (this.contextMenuType === 'library') {
        MenuItem({ content: $r('app.string.ctx_upload_pdf_to_library') })
          .onClick(() => {
            this.onUploadPdfToCollection(0)
          })
        MenuItem({ content: $r('app.string.ctx_add_category') })
          .onClick(() => {
            this.addSubCollection(ROOT_MY_LIBRARY)
          })
        MenuItem({ content: $r('app.string.ctx_export_all_citation') })
          .onClick(() => {
            this.onExportCollectionCitations(0)
          })
      } else if (this.contextMenuType === 'subscriptions') {
        MenuItem({ content: $r('app.string.ctx_add_subscription') })
          .onClick(() => {
            AppStorage.setOrCreate('openAddFeedDialog', Date.now())
          })
        MenuItem({ content: $r('app.string.ctx_refresh_all') })
          .onClick(() => {
            this.refreshAllFeeds()
          })
        MenuItem({ content: $r('app.string.ctx_mark_all_read') })
          .onClick(async () => {
            await DBHelper.markAllRssArticlesRead()
            const keys: string[] = []
            for (let i = 0; i < this.feeds.length; i++) {
              keys.push('feed_' + this.feeds[i].id.toString())
            }
            this.clearFeedUnreadCounts(keys)
            this.feedDataVersion++
          })
        MenuItem({ content: $r('app.string.ctx_clear_unread') })
          .onClick(() => {
            this.clearAllUnreadCount()
          })
      } else if (this.contextMenuType === 'websites') {
        MenuItem({ content: $r('app.string.ctx_add_website') })
          .onClick(() => {
            AppStorage.setOrCreate('openAddWebsite', Date.now())
          })
      } else if (this.contextMenuType === 'website') {
        MenuItem({ content: $r('app.string.ctx_delete_website') })
          .onClick(() => {
            this.confirmDeleteWebsite(this.menuWebsiteId)
          })
      } else if (this.contextMenuType === 'trash') {
        MenuItem({ content: $r('app.string.clear_trash') })
          .onClick(() => {
            this.onEmptyTrash()
          })
      }
    }
    .visibility(this.contextMenuType !== '' ? Visibility.Visible : Visibility.None)
  }

  private handleNodeClick(nodeId: string): void {
    // Clear any stale drag indicator (e.g. a cancelled drag that ended
    // without onItemDrop) — clicking a row is a fresh interaction.
    this.clearDragIndicator()
    // Confirm any active inline edit before switching to a different node
    if (this.editingNodeId.length > 0 && this.editingNodeId !== nodeId) {
      this.confirmInlineEdit()
    }
    // Mobile ergonomics: tapping a collapsed parent selects it AND expands it;
    // tapping an expanded, already-selected parent collapses it. The chevron
    // is never the only way to drill down on a touchscreen.
    if (this.hasChildren(nodeId) && !this.isExpanded(nodeId)) {
      this.toggleExpand(nodeId)
    } else if (this.hasChildren(nodeId) && this.isExpanded(nodeId) &&
      this.selectedId === nodeId) {
      this.toggleExpand(nodeId)
    }
    hilog.info(DOMAIN, TAG, `onClick node: ${nodeId}`)
    this.selectedId = nodeId
    PreferencesUtil.setSelectedNodeId(nodeId)
    if (this.isFeedNode(nodeId)) {
      this.selectedFeedId = this.parseFeedId(nodeId)
      TabManager.openTab(WorkspaceTab.feed(this.parseFeedId(nodeId), this.getNodeLabel(nodeId)))
    } else if (this.isColNode(nodeId)) {
      this.selectedFeedId = 0
      TabManager.openTab(WorkspaceTab.collection(this.parseColId(nodeId), this.getNodeLabel(nodeId)))
    } else if (nodeId === ROOT_MY_LIBRARY) {
      this.selectedFeedId = 0
      TabManager.openTab(WorkspaceTab.library())
    } else if (nodeId === ROOT_SUBSCRIPTIONS) {
      this.selectedFeedId = 0
      TabManager.openTab(WorkspaceTab.subscription())
    } else if (nodeId === ROOT_WEBSITES) {
      this.selectedFeedId = 0
      this.toggleExpand(ROOT_WEBSITES)
      TabManager.openTab(WorkspaceTab.websites())
    } else if (nodeId === COL_UNFILED) {
      this.selectedFeedId = 0
      TabManager.openTab(WorkspaceTab.unfiled())
    } else if (nodeId === COL_READING) {
      this.selectedFeedId = 0
      TabManager.openTab(WorkspaceTab.reading())
    } else if (nodeId === COL_RECENT) {
      this.selectedFeedId = 0
      TabManager.openTab(WorkspaceTab.recent())
    } else if (nodeId === COL_TRASH) {
      this.selectedFeedId = 0
      TabManager.openTab(WorkspaceTab.trash())
    } else if (this.isWebsiteNode(nodeId)) {
      this.selectedFeedId = 0
      const siteId: number = this.parseWebsiteId(nodeId)
      const siteLabel: string = this.getNodeLabel(nodeId)
      let siteUrl: string = ''
      for (let si = 0; si < this.websites.length; si++) {
        if (this.websites[si].id === siteId) {
          siteUrl = this.websites[si].url
          break
        }
      }
      if (siteUrl.length > 0) {
        TabManager.openTab(WorkspaceTab.website(siteId, siteLabel, siteUrl))
      }
    }
  }

  private handleAddButton(): void {
    if (this.selectedId === ROOT_SUBSCRIPTIONS || this.selectedId.startsWith('feed_')) {
      AppStorage.setOrCreate('openAddFeedDialog', Date.now())
      if (!this.isExpanded(ROOT_SUBSCRIPTIONS)) {
        this.toggleExpand(ROOT_SUBSCRIPTIONS)
      }
    } else {
      this.addSubCollection(this.isLibraryNode(this.selectedId) ? this.selectedId : ROOT_MY_LIBRARY)
    }
  }

  private async addSubCollection(parentNodeId: string): Promise<void> {
    if (this.isVirtualLibNode(parentNodeId)) {
      return
    }
    const parentId: number = parentNodeId === ROOT_MY_LIBRARY ? 0 : this.parseColId(parentNodeId)
    if (isNaN(parentId)) {
      return
    }
    try {
      // Append the new collection at the end of its sibling group (FR-005):
      // pass the parent's current max sortOrder + 1 so a name that sorts
      // alphabetically first never lands mid-order.
      const sortOrder: number = this.getNextSiblingSortOrder(parentId)
      const newId: number = await DBHelper.insertCollection('New Category', parentId, sortOrder)
      hilog.info(DOMAIN, TAG, `addSubCollection: id=${newId}, parentId=${parentId}, sortOrder=${sortOrder}`)
      await this.syncLibraryFolders()
      await this.loadCollections()
      if (!this.isExpanded(parentNodeId)) {
        this.toggleExpand(parentNodeId)
      }
      this.selectedId = 'col_' + newId.toString()
      PreferencesUtil.setSelectedNodeId(this.selectedId)
      TabManager.openTab(WorkspaceTab.collection(newId, 'New Category'))
      this.editingNodeId = 'col_' + newId.toString()
      this.editingInput = 'New Category'
      this.editingOldName = 'New Category'
    } catch (e) {
      hilog.error(DOMAIN, TAG, `addSubCollection failed: ${e}`)
    }
  }

  private renameCollection(colId: number): void {
    const nodeId: string = 'col_' + colId.toString()
    for (let i: number = 0; i < this.collections.length; i++) {
      if (this.collections[i].id === colId) {
        this.editingInput = this.collections[i].name
        this.editingOldName = this.collections[i].name
        break
      }
    }
    this.editingNodeId = nodeId
  }

  private async confirmInlineEdit(): Promise<void> {
    if (this.confirmInlineEditGuard) {
      return
    }
    this.confirmInlineEditGuard = true
    if (this.editingNodeId.length === 0) {
      this.confirmInlineEditGuard = false
      return
    }
    const nodeId: string = this.editingNodeId
    const newName: string = this.editingInput.trim()
    const oldName: string = this.editingOldName
    // Clear inline-edit state and set the pending rename so that
    // getNodeDisplayName() returns the new name immediately.
    this.editingNodeId = ''
    this.editingInput = ''
    this.editingOldName = ''
    if (newName.length === 0) {
      // Empty name — cancel editing
      if (oldName === 'New Category') {
        const colId: number = this.parseColId(nodeId)
        if (!isNaN(colId)) {
          await DBHelper.deleteCollection(colId)
          await this.loadCollections()
        }
      }
      this.confirmInlineEditGuard = false
      return
    }
    // Set pending rename so the sidebar Text shows the new name immediately
    this.pendingRenameNodeId = nodeId
    this.pendingRenameName = newName
    // Persist the rename to the database (async)
    const colId: number = this.parseColId(nodeId)
    const col: Collection | null = await DBHelper.queryCollectionById(colId)
    if (col !== null) {
      col.name = newName
      await DBHelper.updateCollection(col)
      await this.syncLibraryFolders()
      this.loadCollections()
      TabManager.updateTabLabel(nodeId, newName)
      this.localDataVersion++
    }
    // Clear the pending rename — loadCollections() has now rebuilt
    // cachedVisibleNodes with the persisted name from the DB.
    this.pendingRenameNodeId = ''
    this.pendingRenameName = ''
    this.confirmInlineEditGuard = false
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message })
    } catch (_e) {
    }
  }

  /**
   * Set a key in feedUnreadCounts and trigger @StorageLink re-render.
   * Direct `this.feedUnreadCounts[key] = val` mutates in-place without
   * replacing the Record reference, so @StorageLink does not detect the change.
   */
  private setFeedUnreadCount(key: string, val: number): void {
    // Build a new Record so @StorageLink detects the reference change
    const updated: Record<string, number> = {} as Record<string, number>
    const keys: string[] = Object.keys(this.feedUnreadCounts)
    for (let i = 0; i < keys.length; i++) {
      updated[keys[i]] = this.feedUnreadCounts[keys[i]]
    }
    updated[key] = val
    this.feedUnreadCounts = updated
  }

  /**
   * Set multiple keys in feedUnreadCounts to 0 and trigger @StorageLink re-render.
   */
  private clearFeedUnreadCounts(keys: string[]): void {
    const updated: Record<string, number> = {} as Record<string, number>
    const allKeys: string[] = Object.keys(this.feedUnreadCounts)
    for (let i = 0; i < allKeys.length; i++) {
      updated[allKeys[i]] = this.feedUnreadCounts[allKeys[i]]
    }
    for (let i = 0; i < keys.length; i++) {
      updated[keys[i]] = 0
    }
    this.feedUnreadCounts = updated
  }

  private handleThemeModeChange(mode: number): void {
    // mode: 0=dark, 1=light, 2=auto
    this.currentColorMode = mode
    const prefNames: string[] = ['dark', 'light', 'auto']
    const prefName: string = prefNames[mode]
    const context: common.UIAbilityContext | undefined =
      AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (context !== undefined) {
      try {
        const colorModes: Array<ConfigurationConstant.ColorMode> = [
          ConfigurationConstant.ColorMode.COLOR_MODE_DARK,
          ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT,
          ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET,
        ]
        context.getApplicationContext().setColorMode(colorModes[mode])
      } catch (e) {
        hilog.error(DOMAIN, TAG, `handleThemeModeChange failed: ${(e as Error).message}`)
      }
    }
    PreferencesUtil.setColorMode(prefName)
    // Update theme palette for runtime colors
    const isDark: boolean = resolveIsDark(mode)
    const schemeId: string = AppStorage.get<string>('currentColorScheme') ?? DEFAULT_SCHEME_ID
    applyThemeToAppStorage(schemeId, isDark)
  }

  /**
   * Trigger the delete particle animation at the position of the given node ID.
   * Uses componentUtils.getRectangleById to locate the node on screen,
   * then converts to coordinates relative to the CollectionTree Stack container.
   */
  private triggerDeleteAnimation(nodeId: string): void {
    try {
      const rect: componentUtils.ComponentInfo = this.getUIContext().getComponentUtils().getRectangleById(nodeId)
      // Get the CollectionTree Stack's own position for relative offset calculation
      const containerRect: componentUtils.ComponentInfo = this.getUIContext().getComponentUtils().getRectangleById('collection_tree_root')
      const x: number = rect.screenOffset.x - containerRect.screenOffset.x + rect.size.width / 2
      const y: number = rect.screenOffset.y - containerRect.screenOffset.y + rect.size.height / 2
      this.deleteAnimX = x
      this.deleteAnimY = y
      this.deleteAnimKey++
      this.deleteAnimActive = true
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `triggerDeleteAnimation: failed to get position for ${nodeId}: ${(e as Error).message}`)
      // Still attempt the animation at fallback position
      this.deleteAnimKey++
      this.deleteAnimActive = true
    }
  }

  private confirmDeleteCollection(colId: number): void {
    let colName: string = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.this_category').id)
    for (let i: number = 0; i < this.collections.length; i++) {
      if (this.collections[i].id === colId) {
        colName = this.collections[i].name
        break
      }
    }
    const nodeKey: string = 'col_node_' + colId.toString()
    this.getUIContext().showAlertDialog({
      title: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.dialog_delete_category_title').id),
      message: I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.confirm_delete_category_msg').id, colName),
      primaryButton: {
        value: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.btn_cancel').id),
        action: () => {}
      },
      secondaryButton: {
        value: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.btn_confirm').id),

        action: () => {
          this.deleteCollection(colId)
        }
      }
    })
  }

  private async deleteCollection(colId: number): Promise<void> {
    try {
      const unfiledCount: number = await DBHelper.deleteCollection(colId)
      const foldersSynced: boolean = await this.syncLibraryFolders(false)
      TabManager.closeTab('col_' + colId.toString())
      this.selectedId = COL_UNFILED
      PreferencesUtil.setSelectedNodeId(COL_UNFILED)
      TabManager.setContext(WorkspaceTab.unfiled())
      await this.loadCollections()
      this.localDataVersion++
      let resultMessage: string = unfiledCount > 0 ?
        I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.msg_category_deleted_with_unfiled').id, unfiledCount.toString()) :
        I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.msg_category_deleted_no_unfiled').id)
      if (!foldersSynced) {
        resultMessage += I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.msg_category_deleted_sync_issue').id)
      }
      this.showToast(resultMessage)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `deleteCollection failed: ${(e as Error).message}`)
      this.showToast(I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.msg_category_delete_failed').id))
    }
  }

  private async syncLibraryFolders(showFailureToast: boolean = true): Promise<boolean> {
    const context: common.UIAbilityContext | undefined = AppStorage.get<common.UIAbilityContext>('abilityContext')
    if (!context) {
      return false
    }
    const success: boolean = await StorageService.syncLibraryStructure(context)
    if (!success && showFailureToast) {
      this.showToast(I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.msg_category_saved_sync_failed').id))
    }
    return success
  }

  private async onFeedAdded(feedId: number): Promise<void> {
    await this.loadFeeds()
    if (!this.isExpanded(ROOT_SUBSCRIPTIONS)) {
      this.toggleExpand(ROOT_SUBSCRIPTIONS)
    }
    this.selectedId = 'feed_' + feedId.toString()
    PreferencesUtil.setSelectedNodeId(this.selectedId)
    this.selectedFeedId = feedId
    this.newlyAddedFeedId = feedId
    const feedLabel: string = this.getNodeLabel(this.selectedId)
    TabManager.openTab(WorkspaceTab.feed(feedId, feedLabel))
  }

  private async refreshFeed(feedId: number): Promise<void> {
    const feed: RssFeed | null = this.findFeedById(feedId)
    if (feed === null) {
      return
    }
    this.refreshingFeedId = feedId
    try {
      const parser: RssParser = new RssParser()
      // Force a full download on user-initiated refreshes (see RssParser.syncFeed).
      await parser.syncFeed(feed, true)
      await DBHelper.cleanupExpiredArticles(feed.id, feed.unreadRetentionDays, feed.readRetentionDays)
      this.loadFeeds()
      this.feedDataVersion++
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Refresh feed failed: ${(e as Error).message}`)
    } finally {
      this.refreshingFeedId = 0
    }
  }

  private async refreshAllFeeds(): Promise<void> {
    const parser: RssParser = new RssParser()
    for (let i: number = 0; i < this.feeds.length; i++) {
      try {
        // User-initiated: full download, no conditional shortcuts.
        await parser.syncFeed(this.feeds[i], true)
        await DBHelper.cleanupExpiredArticles(this.feeds[i].id, this.feeds[i].unreadRetentionDays, this.feeds[i].readRetentionDays)
      } catch (e) {
        hilog.error(DOMAIN, TAG, `Refresh feed ${this.feeds[i].id} failed: ${(e as Error).message}`)
      }
    }
    this.loadFeeds()
    this.feedDataVersion++
  }

  /** Refresh all RSS feeds and reload local article data (including PDF presence indicators). */
  private async refreshAll(): Promise<void> {
    if (this.isRefreshingAll) {
      hilog.info(DOMAIN, TAG, 'refreshAll: already refreshing, skipping')
      return
    }
    hilog.info(DOMAIN, TAG, `refreshAll: starting, feeds count=${this.feeds.length}`)
    this.isRefreshingAll = true
    try {
      await this.refreshAllFeeds()
      // Reload collections and websites (new items may have been added)
      await this.loadCollections()
      await this.loadWebsites()
      // Refresh hasPrimaryAttachment flags from the attachments table
      await DBHelper.refreshAllHasPrimaryAttachment()
      // Bumping localDataVersion triggers loadLocalArticles in Index.
      this.localDataVersion++
      hilog.info(DOMAIN, TAG, 'refreshAll: completed successfully')
    } catch (e) {
      hilog.error(DOMAIN, TAG, `refreshAll failed: ${(e as Error).message}`)
    } finally {
      this.isRefreshingAll = false
    }
  }

  private showEditFeed(feedId: number): void {
    this.editingFeedId = feedId
    this.editFeedController.open()
  }

  private async markAllRead(feedId: number): Promise<void> {
    try {
      await DBHelper.markAllReadByFeedId(feedId)
      const key: string = 'feed_' + feedId.toString()
      this.setFeedUnreadCount(key, 0)
      this.feedDataVersion++
    } catch (e) {
      hilog.error(DOMAIN, TAG, `markAllRead failed: ${e}`)
    }
  }

  private confirmDeleteWebsite(siteId: number): void {
    let siteName: string = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.this_website').id)
    for (let i: number = 0; i < this.websites.length; i++) {
      if (this.websites[i].id === siteId) {
        siteName = this.websites[i].name
        break
      }
    }
    const nodeKey: string = 'website_node_' + siteId.toString()
    this.getUIContext().showAlertDialog({
      title: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.dialog_delete_website_title').id),
      message: I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.confirm_delete_website_msg').id, siteName),
      primaryButton: {
        value: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.btn_cancel').id),
        action: () => {}
      },
      secondaryButton: {
        value: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.btn_confirm').id),
        action: () => {
          this.deleteWebsite(siteId)
        }
      }
    })
  }

  private async deleteWebsite(siteId: number): Promise<void> {
    try {
      await DBHelper.deleteWebsite(siteId)
      TabManager.closeTab('website_' + siteId.toString())
      if (this.selectedId === 'site_' + siteId.toString()) {
        this.selectedId = ROOT_WEBSITES
        PreferencesUtil.setSelectedNodeId(ROOT_WEBSITES)
      }
      await this.loadWebsites()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `deleteWebsite failed: ${e}`)
    }
  }

  private confirmDeleteFeed(feedId: number): void {
    const feed: RssFeed | null = this.findFeedById(feedId)
    const feedTitle: string = feed !== null ? feed.title : I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.this_subscription').id)
    const nodeKey: string = 'feed_node_' + feedId.toString()
    this.getUIContext().showAlertDialog({
      title: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.dialog_unsubscribe_title').id),
      message: I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.confirm_unsubscribe_msg').id, feedTitle),
      primaryButton: {
        value: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.btn_cancel').id),
        action: () => {}
      },
      secondaryButton: {
        value: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.btn_confirm').id),
        fontColor: this.fontError,
        backgroundColor: this.errorBackground,
        action: () => {
          this.deleteFeed(feedId)
        }
      }
    })
  }

  private async deleteFeed(feedId: number): Promise<void> {
    try {
      // Captured before the delete resets shared state: if the user was
      // viewing THIS feed, the closed tab must not leave them on a dead
      // feed list — fall back to the aggregate subscriptions view (FR-006).
      const wasViewingFeed: boolean = this.selectedFeedId === feedId
      await DBHelper.deleteFeed(feedId)
      TabManager.closeTab('feed_' + feedId.toString())
      if (this.selectedId === 'feed_' + feedId.toString()) {
        this.selectedId = ''
        PreferencesUtil.setSelectedNodeId('')
        this.selectedFeedId = 0
      }
      await this.loadFeeds()
      this.feedDataVersion++
      if (wasViewingFeed) {
        TabManager.openTab(WorkspaceTab.subscription())
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `deleteFeed failed: ${e}`)
    }
  }

  private clearAllUnreadCount(): void {
    // Clear unread count for all feeds
    const keys: string[] = []
    for (let i = 0; i < this.feeds.length; i++) {
      keys.push('feed_' + this.feeds[i].id.toString())
    }
    this.clearFeedUnreadCounts(keys)
    this.feedDataVersion++
    hilog.info(DOMAIN, TAG, 'Cleared all unread counts')
  }
}
