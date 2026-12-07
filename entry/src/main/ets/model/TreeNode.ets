export class TreeNode {
  id: string = ''
  name: string = ''
  icon: Resource = $r('sys.symbol.folder')
  parentId: string = ''
  isExpanded: boolean = false
  itemCount: number = 0

  static of(id: string, name: string, icon: Resource, parentId: string, itemCount: number): TreeNode {
    const node: TreeNode = new TreeNode()
    node.id = id
    node.name = name
    node.icon = icon
    node.parentId = parentId
    node.itemCount = itemCount
    return node
  }
}

export class VisibleNode {
  node: TreeNode = new TreeNode()
  depth: number = 0

  static of(node: TreeNode, depth: number): VisibleNode {
    const vn: VisibleNode = new VisibleNode()
    vn.node = node
    vn.depth = depth
    return vn
  }
}
