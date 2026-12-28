import { LayoutMetrics } from '../utils/LayoutMetrics'
import { TreeNode, VisibleNode } from '../model/TreeNode'
import { RssFeed } from '../model/RssFeed'
import { Collection } from '../model/Collection'
import { Website } from '../model/Website'
import { WorkspaceTab } from '../model/WorkspaceTab'
import { DBHelper, CollectionDeletionPreview } from '../model/DBHelper'
import { CollectionDrag, TREE_ROW_HEIGHT, TREE_ROW_SPACE } from '../model/CollectionDrag'
import { MoveCollectionDialog } from './MoveCollectionDialog'
import { SmartImportDialog } from './SmartImportDialog'
import { KeyCode } from '@kit.InputKit'
import { FrameCallback } from '@kit.ArkUI'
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

interface FailedRename {
  nodeId: string
  before: string
  draft: string
}

class TreeTraversalEntry {
  node: TreeNode = new TreeNode()
  depth: number = 0
}

class CollectionUndo {
  id: number = 0
  parentId: number = 0
  position: number = 0
  expected: Collection[] = []
}

class CollectionRevealFrame extends FrameCallback {
  private action: () => void

  constructor(action: () => void) {
    super()
    this.action = action
  }

  onIdle(_time: number): void {
    this.action()
  }
}

@Component
export struct CollectionTree {
  @StorageProp('layoutMetrics') ui: LayoutMetrics = new LayoutMetrics()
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
  onRefreshAllFeeds: () => Promise<void> = async (): Promise<void> => {}
  onFeedRefreshed: (feed: RssFeed) => void = (_feed: RssFeed): void => {}
  onOpenSettings: () => void = () => {}
  @State collections: Array<Collection> = []
  @State feeds: Array<RssFeed> = []
  @State websites: Array<Website> = []
  @State selectedId: string = ''
  @State expandedIds: string[] = []
  @StorageProp('sidebarOrder') @Watch('rebuildVisibleNodes') sidebarOrder: string = PreferencesUtil.defaultSidebarOrder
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
  @Prop @Watch('onViewportChanged') viewportWidth: number = 0
  @State dragNodeId: string = ''
  @State dragTarget: number = -1
  @State dragLine: number = -1
  @State dragY: number = 0
  @State dragPreviewName: string = ''
  @State reviewingDrop: boolean = false
  @State moving: boolean = false
  @State undoMove: CollectionUndo | null = null
  private scroller: Scroller = new Scroller()
  private drag: CollectionDrag | null = null
  private dragSnapshot: Collection[] = []
  private panning: boolean = false
  private gripOffsetX: number = 0
  private gripOffsetY: number = 0
  private edgeTimer: number = -1
  private listHeight: number = 0
  @State private listWidth: number = 0
  @State private renameFailures: FailedRename[] = []
  private draftId: number = 0
  private draftParent: number = 0
  private draftAdded: number = 0
  private creatingDraft: boolean = false
  private collectionLoadToken: number = 0
  private disposed: boolean = false
  private moveDialog: CustomDialogController | null = null
  private bibtexDialog: CustomDialogController | null = null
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

  private editingFeedId: number = 0
  private collectionById: Map<number, Collection> = new Map<number, Collection>()
  private collectionsByParent: Map<number, Array<Collection>> = new Map<number, Array<Collection>>()
  private expandedIdSet: Set<string> = new Set<string>()
  private editFeedController: CustomDialogController = new CustomDialogController({
    builder: EditFeedDialog({
      getFeedId: (): number => this.editingFeedId,
      onFeedUpdated: (id: number, title: string): void => {
        TabManager.updateTabLabel('feed_' + id.toString(), title)
        this.feedDataVersion++
      }
    }),
    alignment: DialogAlignment.Center,
    customStyle: true
  })


  aboutToAppear(): void {
    this.disposed = false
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

  aboutToDisappear(): void {
    this.disposed = true
    this.collectionLoadToken++
    this.cancelDrag()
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

  private feedLoadToken: number = 0

  private async loadFeeds(): Promise<void> {
    const token: number = ++this.feedLoadToken
    try {
      const feeds: RssFeed[] = await DBHelper.queryAllFeeds()
      if (token !== this.feedLoadToken) return
      this.feeds = feeds
      AppStorage.setOrCreate('feedCount', this.feeds.length)
      const counts = await DBHelper.queryAllUnreadCounts()
      if (token !== this.feedLoadToken) return
      this.feedUnreadCounts = counts
      this.rebuildVisibleNodes()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `loadFeeds failed: ${(e as Error).message}`)
    }
  }

  private async loadCollections(): Promise<void> {
    const token: number = ++this.collectionLoadToken
    try {
      const loaded: Collection[] = await DBHelper.queryAllCollections()
      if (this.disposed || token !== this.collectionLoadToken) return
      this.collections = loaded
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
    const byId = new Map<number, Collection>()
    const next: Map<number, Array<Collection>> = new Map<number, Array<Collection>>()
    for (let i: number = 0; i < this.collections.length; i++) {
      const collection: Collection = this.collections[i]
      byId.set(collection.id, collection)
      let children: Array<Collection> | undefined = next.get(collection.parentId)
      if (children === undefined) {
        children = []
        next.set(collection.parentId, children)
      }
      children.push(collection)
    }
    this.collectionById = byId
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
      result.push(TreeNode.of(ROOT_SUBSCRIPTIONS, 'Subscriptions', $r('sys.symbol.doc_text'), '', 0))
      result.push(TreeNode.of(ROOT_MY_LIBRARY, 'My Library', $r('sys.symbol.book'), '', 0))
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
    // Reorder only the three top-level subtrees. Nested database order and
    // the active workspace tab remain unchanged, including during a refresh.
    const order = this.sidebarOrder.split(',')
    const roots: TreeNode[] = this.getChildren('')
    roots.sort((a: TreeNode, b: TreeNode): number => order.indexOf(a.id) - order.indexOf(b.id))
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
    const next = this.buildVisibleNodes()
    // Refreshing a badge or an article must not dismiss a pending confirmation.
    // Any change to the categories or visible row positions invalidates the drop.
    const keep = this.reviewingDrop && next.length === this.cachedVisibleNodes.length &&
      next.every((row: VisibleNode, i: number) => row.node.id === this.cachedVisibleNodes[i].node.id &&
        row.depth === this.cachedVisibleNodes[i].depth) && this.collections.length === this.dragSnapshot.length &&
      this.collections.every((row: Collection, i: number) => {
        const old = this.dragSnapshot[i]
        return row.id === old.id && row.parentId === old.parentId && row.sortOrder === old.sortOrder &&
          row.dateAdded === old.dateAdded && row.name === old.name
      })
    if (!keep) this.cancelDrag()
    this.cachedVisibleNodes = next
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

  private onViewportChanged(): void {
    this.cancelDrag()
  }

  private resizeList(width: number, height: number): void {
    if (width !== this.listWidth || height !== this.listHeight) this.cancelDrag()
    this.listWidth = width
    this.listHeight = height
  }

  private snapshot(): Collection[] {
    return this.collections.map((item: Collection) => item.clone())
  }

  private beginDrag(nodeId: string): void {
    if (this.drag || this.moving || this.editingNodeId || this.confirmInlineEditGuard ||
      this.disposed || this.listHeight <= 0 || this.listWidth <= 0) return
    const dragged: Collection | null = this.findCollectionByNodeId(nodeId)
    if (!dragged) return
    const siblings: Collection[] = this.collectionsByParent.get(dragged.parentId) ?? []
    if (siblings.length < 2) return
    try {
      const session = new CollectionDrag(this.cachedVisibleNodes, nodeId,
        siblings.map((c: Collection) => c.id), this.scroller.currentOffset().yOffset)
      this.dragSnapshot = this.snapshot()
      this.drag = session
      this.dragNodeId = nodeId
      this.dragPreviewName = dragged.name
      this.dragTarget = session.source
      this.dragY = session.origin
      this.dragLine = -1
    } catch (_err) {
      this.cancelDrag()
      return
    }
    try {
      this.getUIContext().getFocusController().requestFocus('grip_' + nodeId)
    } catch (_err) {
      // Keyboard focus is optional for a pointer drag.
    }
  }

  private stopEdgeScroll(): void {
    if (this.edgeTimer !== -1) clearInterval(this.edgeTimer)
    this.edgeTimer = -1
  }

  private cancelDrag(): void {
    this.stopEdgeScroll()
    this.reviewingDrop = false
    this.drag = null
    this.panning = false
    this.gripOffsetX = 0
    this.gripOffsetY = 0
    this.dragSnapshot = []
    this.dragTarget = -1
    this.dragLine = -1
    this.dragNodeId = ''
  }

  private refreshDrop(): void {
    const drag: CollectionDrag | null = this.drag
    if (!drag) return
    const offset: number = this.scroller.currentOffset().yOffset
    const target: number = drag.target(offset + this.dragY)
    this.dragTarget = target
    this.dragLine = target < 0 || target === drag.source ? -1 : drag.line(target, offset)
  }

  private edgeTick(): void {
    if (!this.drag || !this.panning || this.disposed) {
      this.stopEdgeScroll()
      return
    }
    const offset: number = this.scroller.currentOffset().yOffset
    const step: number = this.drag.edgeStep(this.dragY, this.listHeight, offset)
    if (step === 0 || (step < 0 && offset <= 0) || (step > 0 && this.scroller.isAtEnd())) {
      this.stopEdgeScroll()
    } else {
      this.scroller.scrollBy(0, step)
    }
    this.refreshDrop()
  }

  private startGripPan(nodeId: string, event: GestureEvent): void {
    this.beginDrag(nodeId)
    if (!this.drag || this.drag.nodeId !== nodeId) return
    // Resolve the initial contact before the row starts translating.
    const finger = event.fingerList[0]
    if (finger) {
      this.gripOffsetX = finger.localX - event.offsetX - 20
      this.gripOffsetY = finger.localY - event.offsetY - TREE_ROW_HEIGHT / 2
    }
    this.updateDrag(nodeId, event.offsetX, event.offsetY)
  }

  private updateDrag(nodeId: string, dx: number, dy: number): void {
    if (!this.drag || this.drag.nodeId !== nodeId) return
    this.panning = true
    this.dragY = this.drag.origin + dy + this.gripOffsetY
    // The grip is centred 28vp from the right edge of the list.
    const x: number = this.listWidth - 28 + dx + this.gripOffsetX
    if (x > this.listWidth || x < 0 || this.dragY < 0 || this.dragY > this.listHeight) {
      this.stopEdgeScroll()
      this.dragTarget = -1
      this.dragLine = -1
      return
    }
    this.refreshDrop()
    const step: number = this.drag.edgeStep(this.dragY, this.listHeight, this.scroller.currentOffset().yOffset)
    if (step === 0) {
      this.stopEdgeScroll()
    } else if (this.edgeTimer === -1) {
      this.edgeTimer = setInterval(() => this.edgeTick(), 24)
    }
  }

  private endDrag(nodeId: string, dx: number, dy: number, review: boolean = false): void {
    if (!this.drag || this.drag.nodeId !== nodeId) return
    this.updateDrag(nodeId, dx, dy)
    if (review && this.dragTarget >= 0 && this.dragTarget !== this.drag.source) {
      this.stopEdgeScroll()
      this.reviewingDrop = true
      this.panning = false
      return
    }
    this.commitDrop()
  }

  private commitDrop(): void {
    if (!this.drag) return
    const nodeId = this.drag.nodeId
    const target: number = this.dragTarget
    const source: number = this.drag.source
    const expected: Collection[] = this.dragSnapshot
    const id: number = this.parseColId(nodeId)
    const item: Collection | undefined = expected.find((c: Collection) => c.id === id)
    this.cancelDrag()
    if (item && target >= 0 && target !== source) {
      this.saveMove(id, item.parentId, target, expected)
    }
  }

  private shiftRow(id: string): number {
    const target: number = this.dragTarget
    return this.drag ? this.drag.translate(id, target) : 0
  }

  private releaseHold(nodeId: string): void {
    if (this.dragNodeId === nodeId && !this.panning && !this.reviewingDrop) this.cancelDrag()
  }

  private dropDescription(): string {
    const zh = PreferencesUtil.isAppLanguageZh()
    if (!this.drag || this.dragTarget < 0) return zh ? '松开取消' : 'Release to cancel'
    const position = (this.dragTarget + 1) + ' / ' + this.drag.count
    if (this.dragTarget === 0) return position + (zh ? ' · 移到最前' : ' · First')
    const id = this.parseColId(this.drag.nodeId)
    const item = this.collectionById.get(id)
    if (!item) return position
    const siblings = this.collectionsByParent.get(item.parentId)
    const prior = siblings?.[this.dragTarget > this.drag.source ? this.dragTarget : this.dragTarget - 1]
    if (!prior) return position
    return position + (zh ? ' · 放到「' + prior.name + '」之后' : ' · After ' + prior.name)
  }

  private adjustDrop(delta: number): void {
    if (!this.drag || !this.reviewingDrop) return
    const target = Math.min(this.drag.count - 1, Math.max(0, this.dragTarget + delta))
    this.dragTarget = target
    const y = this.drag.line(target, this.scroller.currentOffset().yOffset)
    const bottom = Math.max(0, this.listHeight - 184)
    if (y < 0 || y > bottom) this.scroller.scrollBy(0, y < 0 ? y : y - bottom)
    this.dragLine = target === this.drag.source ? -1 : this.drag.line(target, this.scroller.currentOffset().yOffset)
  }

  private handleGripKey(nodeId: string, event: KeyEvent): boolean {
    if (event.type !== KeyType.Down) return false
    if (event.keyCode === KeyCode.KEYCODE_ESCAPE && this.drag) {
      this.cancelDrag()
      return true
    }
    if (this.drag || this.moving || !event.getModifierKeyState) return false
    if (event.keyCode === KeyCode.KEYCODE_F2) {
      const selected = this.parseColId(nodeId)
      if (selected <= 0) return false
      this.renameCollection(selected)
      return true
    }
    if (event.keyCode === KeyCode.KEYCODE_Z && event.getModifierKeyState(['Ctrl']) && this.undoMove) {
      this.undoLastMove()
      return true
    }
    if (!event.getModifierKeyState(['Alt'])) return false
    const id: number = this.parseColId(nodeId)
    if (event.keyCode === KeyCode.KEYCODE_DPAD_UP) this.moveCollectionUp(id)
    else if (event.keyCode === KeyCode.KEYCODE_DPAD_DOWN) this.moveCollectionDown(id)
    else if (event.keyCode === KeyCode.KEYCODE_MOVE_HOME) this.moveToEdge(id, false)
    else if (event.keyCode === KeyCode.KEYCODE_MOVE_END) this.moveToEdge(id, true)
    else return false
    return true
  }

  private commitCollectionReorder(item: Collection, position: number): void {
    if (position < 0 || position === this.getSiblingGroupIndex(item.id)) return
    this.saveMove(item.id, item.parentId, position, this.snapshot())
  }

  private moveToEdge(id: number, bottom: boolean): void {
    const item: Collection | null = this.findCollectionByColId(id)
    if (!item) return
    const siblings: Collection[] = this.collectionsByParent.get(item.parentId) ?? []
    this.commitCollectionReorder(item, bottom ? siblings.length - 1 : 0)
  }

  private openMoveDialog(id: number, byPosition: boolean): void {
    if (this.moving || this.drag || !this.findCollectionByColId(id)) return
    const expected: Collection[] = this.snapshot()
    this.moveDialog = new CustomDialogController({
      builder: MoveCollectionDialog({
        items: expected,
        movingId: id,
        byPosition: byPosition,
        onMove: (parentId: number, position: number): void => {
          this.saveMove(id, parentId, position, expected)
        }
      }),
      alignment: this.viewportWidth < 600 ? DialogAlignment.Bottom : DialogAlignment.Center,
      customStyle: true
    })
    this.moveDialog.open()
  }

  private importBibtex(collectionId: number): void {
    this.bibtexDialog = new CustomDialogController({
      builder: SmartImportDialog({
        bibtexCollectionId: collectionId,
        onImported: (): void => {
          AppStorage.setOrCreate('localDataVersion', (AppStorage.get<number>('localDataVersion') ?? 0) + 1)
        }
      }),
      alignment: this.viewportWidth < 600 ? DialogAlignment.Bottom : DialogAlignment.Center,
      customStyle: true,
      autoCancel: false
    })
    this.bibtexDialog.open()
  }

  private undoLastMove(): void {
    const last: CollectionUndo | null = this.undoMove
    if (!last || this.moving || this.drag) return
    this.saveMove(last.id, last.parentId, last.position, last.expected, true)
  }

  private revealMove(id: number, parentId: number): void {
    const open: Set<string> = new Set<string>(this.expandedIds)
    open.add(ROOT_MY_LIBRARY)
    const seen: Set<number> = new Set<number>()
    let current: number = parentId
    while (current > 0 && !seen.has(current)) {
      seen.add(current)
      open.add('col_' + current.toString())
      current = this.findCollectionByColId(current)?.parentId ?? 0
    }
    this.expandedIds = Array.from(open)
    this.rebuildExpandedIdSet()
    PreferencesUtil.setExpandedIds(this.expandedIds)
    this.rebuildVisibleNodes()
    this.getUIContext().postFrameCallback(new CollectionRevealFrame(() => {
      if (this.disposed || this.drag || this.listHeight <= 0) return
      const index: number = this.findVisibleIndexByNodeId('col_' + id.toString())
      if (index < 0) return
      const top: number = index * (TREE_ROW_HEIGHT + TREE_ROW_SPACE) - this.scroller.currentOffset().yOffset
      if (top < 0 || top + TREE_ROW_HEIGHT > this.listHeight) {
        this.scroller.scrollToIndex(index, false, ScrollAlign.CENTER)
      }
    }))
  }

  private message(resource: Resource): void {
    if (!this.disposed) this.showToast(I18nUtil.getString(this.getUIContext().getHostContext() as Context, resource.id))
  }

  private async saveMove(id: number, parentId: number, position: number, expected: Collection[],
    undo: boolean = false): Promise<void> {
    if (this.moving || this.disposed || this.drag || this.confirmInlineEditGuard || this.editingNodeId) return
    const source: Collection | undefined = expected.find((item: Collection) => item.id === id)
    if (!source) return
    const original: number = expected.filter((item: Collection) => item.parentId === source.parentId)
      .findIndex((item: Collection) => item.id === id)
    if (source.parentId === parentId && position === original) return
    this.moving = true
    try {
      let committed: Collection[]
      try {
        committed = await DBHelper.moveCollection(id, parentId, position, expected)
      } catch (_err) {
        // Preview translations have already been cleared. Never publish a partial order.
        if (!this.disposed) {
          if (undo) this.undoMove = null
          await this.loadCollections()
          this.message($r('app.string.collection_move_failed'))
        }
        return
      }
      if (!this.disposed) {
        this.collectionLoadToken++
        this.collections = committed
        this.rebuildCollectionIndex()
        if (undo) {
          this.undoMove = null
          this.message($r('app.string.collection_undone'))
        } else {
          const reverse: CollectionUndo = new CollectionUndo()
          reverse.id = id
          reverse.parentId = source.parentId
          reverse.position = original
          reverse.expected = this.snapshot()
          this.undoMove = reverse
        }
        try {
          this.revealMove(id, parentId)
        } catch (_err) {
          this.rebuildVisibleNodes()
        }
      }
      if (source.parentId !== parentId) {
        // The DB transaction is already durable. Do not undo it on a filesystem sync failure.
        let synced: boolean = false
        try {
          synced = await this.syncLibraryFolders(false)
        } catch (_err) {
          hilog.warn(DOMAIN, TAG, 'Folder sync failed after collection move')
        }
        if (!synced) this.message($r('app.string.msg_category_saved_sync_failed'))
        if (!this.disposed) this.localDataVersion++
        else AppStorage.setOrCreate('localDataVersion', (AppStorage.get<number>('localDataVersion') ?? 0) + 1)
      }
    } finally {
      if (!this.disposed) this.moving = false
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
          Text(this.moving ? $r('app.string.collection_moving') : $r('app.string.nav_library'))
            .fontSize(this.ui.body)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.fontPrimary)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (this.dragNodeId.length > 0) {
            Button({ type: ButtonType.Circle }) {
              SymbolGlyph($r('sys.symbol.xmark')).fontSize(14).fontColor([this.fontSecondary])
            }
            .width(32).height(32).padding(0).backgroundColor(this.buttonSecondaryBg)
            .accessibilityText($r('app.string.collection_cancel_drag'))
            .onClick(() => this.cancelDrag())
          }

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
        .height(this.ui.control)
        .padding({ left: 12, right: 12 })
        .alignItems(VerticalAlign.Center)

        if (this.renameFailures.length > 0) {
          Row({ space: 6 }) {
            Column({ space: 2 }) {
              Text(PreferencesUtil.isAppLanguageZh() ? '重命名失败' : 'Rename failed')
                .fontSize(this.ui.caption).fontColor(this.fontError)
              Text(this.renameFailures[0].before + ' → ' + this.renameFailures[0].draft)
                .fontSize(this.ui.caption).fontColor(this.fontPrimary).maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .bindTips(this.renameFailures[0].before + ' → ' + this.renameFailures[0].draft)
            }.alignItems(HorizontalAlign.Start).layoutWeight(1)
            Button($r('app.string.btn_retry')).fontSize(this.ui.secondary).fontColor(this.fontAccent)
              .height(this.ui.control).backgroundColor(this.componentBackground).padding({ left: 8, right: 8 })
              .onClick(() => this.retryRename())
            Button('×').fontColor(this.fontSecondary).height(this.ui.control).width(32).padding(0)
              .accessibilityText($r('app.string.btn_cancel')).backgroundColor(Color.Transparent)
              .onClick(() => { this.renameFailures = this.renameFailures.slice(1) })
          }.width('100%').backgroundColor(this.errorBackground).borderRadius(10).padding(8)
        }
        Stack({ alignContent: Alignment.TopStart }) {
          List({ space: TREE_ROW_SPACE, scroller: this.scroller }) {
            ForEach(this.cachedVisibleNodes, (vn: VisibleNode) => {
              ListItem() {
                Row() {
                  // Keep the long-press/right-click menu off the gesture target.
                  this.NodeContent(vn)
                  if (this.isColNode(vn.node.id) && this.editingNodeId !== vn.node.id) {
                    this.SortGrip(vn.node.id)
                  }
                }
                .id(this.getAnimNodeId(vn.node.id))
                .width('100%').height(TREE_ROW_HEIGHT)
                .borderRadius(6)
                .backgroundColor(this.selectedId === vn.node.id ? this.rowSelected : this.transparent)
                .opacity(this.dragNodeId === vn.node.id && !this.reviewingDrop ? 0.22 : 1)
                .translate({ y: this.shiftRow(vn.node.id) })
                .animation({ duration: this.dragNodeId.length > 0 ? 100 : 0, curve: Curve.EaseOut })
              }
            }, (vn: VisibleNode) => vn.node.id + '_' + vn.depth.toString() + '_' + vn.node.name +
              (vn.node.id === this.pendingRenameNodeId ? '_r' : '') +
              (this.isExpanded(vn.node.id) ? '_e' : '_c') + (this.hasChildren(vn.node.id) ? '_p' : '_l'))
          }
          .width('100%').height('100%')
          .padding({ left: 8, right: 8 })
          .enabled(!this.moving && !this.reviewingDrop)
          .edgeEffect(EdgeEffect.None)
          .onAreaChange((_old: Area, area: Area) => {
            if (typeof area.width === 'number' && typeof area.height === 'number') {
              this.resizeList(area.width, area.height)
            }
          })
          this.DragOverlay()
        }
        .width('100%').layoutWeight(1).clip(true)
      }
      .width('100%')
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
    .width('100%')
    .height('100%')
    .alignContent(Alignment.Center)
    .id('collection_tree_root')
  }

  private fullPath(node: TreeNode): string {
    if (!this.isColNode(node.id)) {
      const label = this.getHeaderDisplayLabel(node)
      return typeof label === 'string' ? label :
        I18nUtil.getString(this.getUIContext().getHostContext() as Context, label.id)
    }
    const names: string[] = [this.getNodeDisplayName(node) as string]
    const seen = new Set<number>()
    let parent = node.parentId
    while (this.isColNode(parent)) {
      const id = this.parseColId(parent)
      if (seen.has(id)) break
      seen.add(id)
      const row = this.collectionById.get(id)
      if (!row) break
      names.push(row.name)
      parent = row.parentId ? 'col_' + row.parentId : ROOT_MY_LIBRARY
    }
    return names.reverse().join(' › ')
  }

  @Builder
  NodeContent(vn: VisibleNode) {
    Row() {
      Row()
        .width(Math.min(vn.depth, 4) * Math.max(4, Math.min(18, (this.listWidth - 198) / 4)))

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
          .fontSize(this.ui.body)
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
          .fontSize(this.ui.body)
          .fontColor(this.selectedId === vn.node.id ? this.fontAccent : this.fontPrimary)
          .fontWeight(this.selectedId === vn.node.id ? FontWeight.Medium : FontWeight.Normal)
          .bindTips(this.fullPath(vn.node)).accessibilityText(this.fullPath(vn.node))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }

      if (this.isFeedNode(vn.node.id) && this.getUnreadCount(vn.node.id) > 0) {
        Text(this.getUnreadCount(vn.node.id).toString())
          .fontSize(this.ui.caption)
          .fontColor(this.fontOnBrand)
          .backgroundColor(this.brandPrimary)
          .borderRadius(8)
          .padding({ left: 5, right: 5, top: 1, bottom: 1 })
          .margin({ left: 4 })
      }

      if (vn.node.id === ROOT_SUBSCRIPTIONS) {
        Text('+')
          .fontSize(this.ui.title)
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
          .fontSize(this.ui.title)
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
          .fontSize(this.ui.title)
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
    .layoutWeight(1).height(TREE_ROW_HEIGHT)
    .padding({ left: 8, right: 4 })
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

  @Builder
  SortGrip(nodeId: string) {
    Column({ space: 3 }) {
      ForEach([0, 1, 2], (line: number) => {
        Row({ space: 3 }) {
          Row().width(3).height(3).borderRadius(2).backgroundColor(this.dragNodeId === nodeId ? this.brandPrimary : this.fontTertiary)
          Row().width(3).height(3).borderRadius(2).backgroundColor(this.dragNodeId === nodeId ? this.brandPrimary : this.fontTertiary)
        }
      }, (line: number) => line.toString())
    }
    .id('grip_' + nodeId)
    .width(40).height(TREE_ROW_HEIGHT).justifyContent(FlexAlign.Center)
    .focusable(true).borderRadius(6)
    .accessibilityText($r('app.string.collection_grip'))
    .onKeyEvent((event: KeyEvent) => this.handleGripKey(nodeId, event))
    .priorityGesture(
      GestureGroup(GestureMode.Parallel,
        LongPressGesture({ duration: 280 })
          .onAction(() => this.beginDrag(nodeId))
          .onActionEnd(() => this.releaseHold(nodeId))
          .onActionCancel(() => this.releaseHold(nodeId)),
        PanGesture({ fingers: 1, direction: PanDirection.All, distance: 5 })
          .onActionStart((event: GestureEvent) => this.startGripPan(nodeId, event))
          .onActionUpdate((event: GestureEvent) => this.updateDrag(nodeId, event.offsetX, event.offsetY))
          .onActionEnd((event: GestureEvent) => this.endDrag(nodeId, event.offsetX, event.offsetY, true))
          .onActionCancel(() => {
            if (this.dragNodeId === nodeId && !this.reviewingDrop) this.cancelDrag()
          })
      )
    )
  }

  @Builder
  DragOverlay() {
    if (this.dragLine >= 0) {
      Row()
        .width('92%').height(2).backgroundColor(this.brandPrimary)
        .position({ x: '4%', y: this.dragLine })
        .hitTestBehavior(HitTestMode.None)
    }
    if (this.reviewingDrop) {
      Column({ space: 6 }) {
        if (this.listHeight >= 158) {
          Text(this.dragPreviewName).fontColor(this.fontPrimary).fontSize(this.ui.body)
            .fontWeight(FontWeight.Medium).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
        }
        Row({ space: 4 }) {
          Text(this.dropDescription()).layoutWeight(1).maxLines(2).fontSize(this.ui.caption)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor(this.fontAccent)
          Button('↑').width(this.ui.control).height(this.ui.control).padding(0)
            .backgroundColor(this.buttonSecondaryBg).fontColor(this.fontPrimary)
            .enabled(this.dragTarget > 0).accessibilityText(PreferencesUtil.isAppLanguageZh() ? '向上调整' : 'Move up')
            .onClick(() => this.adjustDrop(-1))
          Button('↓').width(this.ui.control).height(this.ui.control).padding(0)
            .backgroundColor(this.buttonSecondaryBg).fontColor(this.fontPrimary)
            .enabled(this.dragTarget + 1 < (this.drag?.count ?? 0))
            .accessibilityText(PreferencesUtil.isAppLanguageZh() ? '向下调整' : 'Move down')
            .onClick(() => this.adjustDrop(1))
        }.width('100%')
        Row({ space: 6 }) {
          Button($r('app.string.btn_cancel')).layoutWeight(1).fontSize(this.ui.secondary).height(this.ui.control)
            .backgroundColor(this.buttonSecondaryBg).fontColor(this.fontPrimary).onClick(() => this.cancelDrag())
          Button(PreferencesUtil.isAppLanguageZh() ? '确认位置' : 'Confirm').layoutWeight(1.35)
            .height(this.ui.control).fontSize(this.ui.secondary).backgroundColor(this.brandPrimary).fontColor(this.fontOnBrand)
            .onClick(() => this.commitDrop())
        }.width('100%')
      }.width('100%').padding(10).backgroundColor(this.componentBackground).borderRadius(12)
        .shadow({ radius: 10, color: this.hoverOverlay })
        .align(Alignment.Bottom).position({ bottom: 0, left: 0 })
    } else if (this.dragNodeId.length > 0) {
      Row({ space: 6 }) {
        SymbolGlyph($r('sys.symbol.folder')).fontSize(16).fontColor([this.fontAccent])
        Column() {
          Text(this.dragPreviewName).fontSize(this.ui.secondary).fontWeight(FontWeight.Medium)
            .fontColor(this.fontPrimary).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.dropDescription()).fontSize(this.ui.caption).fontColor(this.fontAccent)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }
      .width('88%').height(48).padding({ left: 10, right: 10 })
      .backgroundColor(this.componentBackground).borderRadius(9)
      .border({ width: 1, color: this.dragTarget >= 0 ? this.brandPrimary : this.fontTertiary })
      .shadow({ radius: 8, color: this.hoverOverlay, offsetY: 3 })
      .opacity(this.dragTarget >= 0 ? 0.96 : 0.6)
      .position({ x: 12, y: Math.min(Math.max(0, this.dragY - 24), Math.max(0, this.listHeight - 48)) })
      .hitTestBehavior(HitTestMode.None)
    }
  }

  @Builder
  nodeContextMenuBuilder() {
    Menu() {
      if (this.contextMenuType === 'feed') {
        MenuItem({ content: $r('app.string.ctx_edit_subscription') })
          .onClick(() => {
            this.showEditFeed(this.menuFeedId)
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
        MenuItem({ content: $r('app.string.ctx_import_bibtex') })
          .onClick(() => this.importBibtex(this.menuColId))
        MenuItem({ content: $r('app.string.ctx_add_subcategory') })
          .onClick(() => {
            this.addSubCollection('col_' + this.menuColId.toString())
          })
        MenuItem({ content: $r('app.string.ctx_rename') })
          .onClick(() => {
            this.renameCollection(this.menuColId)
          })
        if (this.canMoveCollectionUp(this.menuColId)) {
          MenuItem({ content: $r('app.string.ctx_move_top') })
            .onClick(() => this.moveToEdge(this.menuColId, false))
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
          MenuItem({ content: $r('app.string.ctx_move_bottom') })
            .onClick(() => this.moveToEdge(this.menuColId, true))
        }
        if (this.canMoveCollectionUp(this.menuColId) || this.canMoveCollectionDown(this.menuColId)) {
          MenuItem({ content: $r('app.string.ctx_move_position') })
            .onClick(() => this.openMoveDialog(this.menuColId, true))
        }
        MenuItem({ content: $r('app.string.ctx_move_parent') })
          .onClick(() => this.openMoveDialog(this.menuColId, false))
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
        MenuItem({ content: $r('app.string.ctx_import_bibtex') })
          .onClick(() => this.importBibtex(0))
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
    // Clicking a row is a fresh interaction.
    this.cancelDrag()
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
    if (this.creatingDraft || this.confirmInlineEditGuard || this.editingNodeId || this.isVirtualLibNode(parentNodeId)) {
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
      this.creatingDraft = true
      const added = Date.now()
      const newId: number = await DBHelper.insertCollection('New Category', parentId, sortOrder, added)
      hilog.info(DOMAIN, TAG, `addSubCollection: id=${newId}, parentId=${parentId}, sortOrder=${sortOrder}`)
      await this.syncLibraryFolders()
      await this.loadCollections()
      if (!this.isExpanded(parentNodeId)) {
        this.toggleExpand(parentNodeId)
      }
      this.selectedId = 'col_' + newId.toString()
      PreferencesUtil.setSelectedNodeId(this.selectedId)
      TabManager.openTab(WorkspaceTab.collection(newId, 'New Category'))
      this.draftId = newId
      this.draftAdded = added
      this.draftParent = parentId
      this.editingNodeId = 'col_' + newId.toString()
      this.editingInput = 'New Category'
      this.editingOldName = 'New Category'
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'addSubCollection failed')
    } finally {
      this.creatingDraft = false
    }
  }

  private renameCollection(colId: number): void {
    if (this.creatingDraft || this.editingNodeId || this.confirmInlineEditGuard) return
    const row = this.collections.find((col: Collection) => col.id === colId)
    if (!row) return
    this.draftId = 0
    this.editingNodeId = 'col_' + colId
    this.editingOldName = row.name
    this.editingInput = this.renameFailures.find((r: FailedRename) => r.nodeId === this.editingNodeId)?.draft ?? row.name
  }

  private retryRename(): void {
    if (this.editingNodeId || this.confirmInlineEditGuard || this.creatingDraft) return
    const fail = this.renameFailures[0]
    if (!fail) return
    const id = this.parseColId(fail.nodeId)
    this.renameCollection(id)
    if (this.editingNodeId && this.editingOldName === fail.before) {
      this.confirmInlineEdit()
    } else {
      this.showToast(PreferencesUtil.isAppLanguageZh() ? '分类已变化，请重新确认名称' : 'Collection changed. Review its name.')
    }
  }

  private async confirmInlineEdit(): Promise<void> {
    if (this.confirmInlineEditGuard || !this.editingNodeId) return
    const nodeId = this.editingNodeId
    const colId = this.parseColId(nodeId)
    const newName = this.editingInput.trim()
    const oldName = this.editingOldName
    const isDraft = this.draftId === colId
    this.confirmInlineEditGuard = true
    this.editingNodeId = ''
    this.editingInput = ''
    this.editingOldName = ''
    this.draftId = 0
    try {
      if (!newName || newName === oldName) {
        if (!newName && isDraft && await DBHelper.discardCollectionDraft(colId, this.draftParent, this.draftAdded)) {
          TabManager.closeTab(nodeId)
          await this.loadCollections()
          this.localDataVersion++
          await this.syncLibraryFolders()
        }
        return
      }
      this.pendingRenameNodeId = nodeId
      this.pendingRenameName = newName
      try {
        await DBHelper.renameCollection(colId, oldName, newName)
      } catch (_error) {
        const failed: FailedRename = { nodeId: nodeId, before: oldName, draft: newName }
        this.renameFailures = [failed].concat(this.renameFailures.filter((row: FailedRename) => row.nodeId !== nodeId))
        await this.loadCollections()
        return
      }
      this.renameFailures = this.renameFailures.filter((row: FailedRename) => row.nodeId !== nodeId)
      TabManager.updateTabLabel(nodeId, newName)
      this.localDataVersion++
      await this.loadCollections()
      await this.syncLibraryFolders()
    } catch (_error) {
      this.showToast(PreferencesUtil.isAppLanguageZh() ? '分类刷新失败，请重试' : 'Could not refresh collections. Retry.')
    } finally {
      this.pendingRenameNodeId = ''
      this.pendingRenameName = ''
      this.confirmInlineEditGuard = false
    }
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

  private async confirmDeleteCollection(colId: number): Promise<void> {
    let preview: CollectionDeletionPreview
    try {
      preview = await DBHelper.collectionDeletionPreview(colId)
    } catch (_error) {
      this.showToast(PreferencesUtil.isAppLanguageZh() ? '分类已变化，请刷新后重试' : 'Refresh collections and retry.')
      return
    }
    let colName: string = I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.this_category').id)
    for (let i: number = 0; i < this.collections.length; i++) {
      if (this.collections[i].id === colId) {
        colName = this.collections[i].name
        break
      }
    }
    const impact = PreferencesUtil.isAppLanguageZh() ?
      '包含 ' + (preview.ids.length - 1) + ' 个子分类，涉及 ' + preview.articleCount + ' 篇文献。文献和附件仍保留。' :
      (preview.ids.length - 1) + ' subcollections, ' + preview.articleCount + ' items. Items and files will be kept.'
    this.getUIContext().showAlertDialog({
      title: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.dialog_delete_category_title').id),
      message: I18nUtil.format(this.getUIContext().getHostContext() as Context, $r('app.string.confirm_delete_category_msg').id,
        colName) + '\n' + impact,
      primaryButton: {
        value: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.btn_cancel').id),
        action: () => {}
      },
      secondaryButton: {
        value: I18nUtil.getString(this.getUIContext().getHostContext() as Context, $r('app.string.btn_confirm').id),

        action: () => {
          this.deleteCollection(colId, preview)
        }
      }
    })
  }

  private async deleteCollection(colId: number, preview: CollectionDeletionPreview): Promise<void> {
    try {
      const unfiledCount: number = await DBHelper.deleteCollection(colId, preview.stamp)
      const foldersSynced: boolean = await this.syncLibraryFolders(false)
      for (const id of preview.ids) TabManager.closeTab('col_' + id.toString())
      this.renameFailures = this.renameFailures.filter((row: FailedRename) => !preview.ids.includes(this.parseColId(row.nodeId)))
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
      this.onFeedRefreshed(feed)
      await DBHelper.cleanupExpiredArticles(feed.id, feed.unreadRetentionDays, feed.readRetentionDays)
      this.loadFeeds()
      this.feedDataVersion++
    } catch (e) {
      if ((RssParser.insertedBeforeFailure(e as Error) ?? 0) > 0) this.feedDataVersion++
      hilog.error(DOMAIN, TAG, `Refresh feed failed: ${(e as Error).message}`)
    } finally {
      this.refreshingFeedId = 0
    }
  }

  private async refreshAllFeeds(): Promise<void> {
    // Index also owns the first fetch when an empty feed becomes visible.
    // Use its refresh pass and shared feedDataVersion notification.
    await this.onRefreshAllFeeds()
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
