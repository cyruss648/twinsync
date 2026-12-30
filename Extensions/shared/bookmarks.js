// The two browser trees use unrelated identifiers. Only the two selected roots
// have aliases. An ID outside the scope stays visible as an exclusion so that a
// move out of scope is not mistaken for a deletion.
export class BookmarkError extends Error {}
export class RootsChanged extends BookmarkError {
  constructor() { super('书签目录或账号已变化，请在双栖中重新确认同步范围。'); }
}

const invalid = () => { throw new BookmarkError('书签数据无效，请重新预览。'); };
const stale = () => { throw new BookmarkError('书签已变化，已停止写入。请重新预览。'); };
const protectedFolder = () => { throw new BookmarkError('文件夹包含未同步的内容，不能移动或删除。请先在浏览器中整理。'); };
const canonicalURL = () => { throw new BookmarkError('浏览器会改写网址，请先在双栖中改为规范网址并重新预览。'); };
const rootID = side => side === 'chrome' ? '0' : 'root________';
const realID = value => typeof value === 'string' && /^[a-zA-Z0-9_-]{1,128}$/.test(value);
const temporary = value => typeof value === 'string' && value.startsWith('@new.') && value.length > 5;
const isFolder = node => node.url == null && (!node.type || node.type === 'folder');

export function safeBookmarkURL(value) {
  if (typeof value !== 'string' || !/^https?:\/\/[^/?#]+/i.test(value) ||
      /[\u0000-\u001f\u007f\\]/.test(value) || /^https?:\/\/[^/?#]*@/i.test(value)) return false;
  try {
    const url = new URL(value);
    return (url.protocol === 'http:' || url.protocol === 'https:') &&
      !!url.hostname && !url.username && !url.password;
  } catch {
    return false;
  }
}

function syncable(node) {
  return !node.unmodifiable && !node.folderType && (isFolder(node) ||
    ((!node.type || node.type === 'bookmark') && safeBookmarkURL(node.url)));
}

function describeRoots(nodes, side) {
  const roots = [];
  const seen = new Set();
  if (!Array.isArray(nodes)) throw new RootsChanged();
  for (const node of nodes) {
    if (!realID(node?.id) || seen.has(node.id)) throw new RootsChanged();
    seen.add(node.id);
    if (node.unmodifiable || !isFolder(node)) continue;
    let kind;
    if (side === 'chrome') {
      if (node.folderType === 'bookmarks-bar') kind = 'bar';
      if (node.folderType === 'other') kind = 'other';
    } else {
      if (node.id === 'toolbar_____') kind = 'bar';
      if (node.id === 'unfiled_____') kind = 'other';
    }
    if (kind) roots.push({
      id: node.id, title: node.title || (kind === 'bar' ? '书签栏' : '其他书签'),
      kind, syncing: node.syncing === true
    });
  }
  return roots;
}

export async function discoverRoots(bookmarks, side) {
  // Before an explicit pairing, avoid retrieving the user's bookmark tree.
  return describeRoots(await bookmarks.getChildren(rootID(side)), side);
}

function checkRoots(initial, latest, selection) {
  const same = initial.length === latest.length && initial.every(old =>
    latest.some(root => root.id === old.id && root.kind === old.kind && root.syncing === old.syncing));
  if (!same) throw new RootsChanged();
  const roots = new Map();
  for (const kind of ['bar', 'other']) {
    if (selection[kind] == null) continue;
    const root = latest.find(r => r.kind === kind && r.id === selection[kind]);
    if (!root) throw new RootsChanged();
    roots.set('@' + kind, root.id);
  }
  if (!roots.size) invalid();
  return roots;
}

export async function readSnapshot(bookmarks, side, initial, selection) {
  const tree = await bookmarks.getTree();
  if (tree?.length !== 1 || tree[0]?.id !== rootID(side)) throw new RootsChanged();
  const nodes = tree[0].children;
  const roots = checkRoots(initial, describeRoots(nodes, side), selection);
  const aliases = new Map(Array.from(roots, ([alias, id]) => [id, alias]));
  const seen = new Set([rootID(side)]);
  const items = [];
  const excluded = [];
  const parents = new Map();
  const protectedFolders = new Set();
  const stack = [];
  function pushChildren(node, parent) {
    if (!Array.isArray(node.children)) invalid();
    for (let i = node.children.length - 1; i >= 0; --i) {
      stack.push({ node: node.children[i], parent, expected: node.id });
    }
  }
  for (const node of nodes) {
    const alias = aliases.get(node.id);
    if (alias) {
      if (seen.has(node.id)) invalid();
      seen.add(node.id);
      pushChildren(node, alias);
    } else {
      stack.push({ node, parent: null, expected: rootID(side) });
    }
  }
  // Use an explicit stack to accommodate deeply nested imported folders.
  while (stack.length) {
    const { node, parent, expected } = stack.pop();
    if (!realID(node?.id) || seen.has(node.id) || node.parentId !== expected) invalid();
    seen.add(node.id);
    const included = parent !== null && syncable(node);
    if (included) {
      if (typeof node.title !== 'string') invalid();
      const mark = { id: node.id, parent, title: node.title };
      if (!isFolder(node)) mark.url = node.url;
      else parents.set(node.id, parent);
      items.push(mark);
    } else {
      excluded.push(node.id);
      if (parent !== null && !roots.has(parent)) protectedFolders.add(parent);
    }
    if (isFolder(node)) pushChildren(node, included ? node.id : null);
    else if (node.children != null) invalid();
  }
  // Set iteration visits newly added ancestors. This keeps the scan linear
  // even for deeply nested imported trees with many unsupported descendants.
  for (const id of protectedFolders) {
    const parent = parents.get(id);
    if (!parent) invalid();
    if (!roots.has(parent)) protectedFolders.add(parent);
  }
  return { items, excluded, protectedFolders: [...protectedFolders] };
}

function validateOperations(operations, side, roots) {
  if (!Array.isArray(operations)) invalid();
  const created = new Set();
  const opIDs = new Set();
  const existingURLs = new Map();
  const folders = new Set();
  const known = value => realID(value) || created.has(value);
  const rootIDs = new Set(roots.values());
  const valid = (mark, isNew = false) => {
    if (!mark || typeof mark.title !== 'string' ||
        !(roots.has(mark.parent) || known(mark.parent)) ||
        rootIDs.has(mark.id) || rootIDs.has(mark.parent) ||
        (isNew ? !temporary(mark.id) || created.has(mark.id) : !known(mark.id)) ||
        (mark.url != null && !safeBookmarkURL(mark.url))) invalid();
  };
  for (const op of operations) {
    if (op?.side !== side || !op.id || typeof op.id !== 'string' || opIDs.has(op.id)) invalid();
    opIDs.add(op.id);
    const { before, after, kind } = op;
    if (after?.url != null) {
      if (!safeBookmarkURL(after.url)) invalid();
      if (new URL(after.url).href !== after.url) {
        if (after.url !== before?.url || !realID(before.id)) canonicalURL();
        existingURLs.set(before.id, before.url);
      }
    }
    if (kind === 'create') {
      if (before != null) invalid();
      valid(after, true);
      created.add(after.id);
      continue;
    }
    valid(before);
    if ((kind === 'move' || kind === 'delete') && before.url == null && realID(before.id)) {
      folders.add(before.id);
    }
    if (kind === 'delete') {
      if (after != null) invalid();
      continue;
    }
    valid(after);
    if (before.id !== after.id || (before.url == null) !== (after.url == null)) invalid();
    if (kind === 'move') {
      if (before.title !== after.title || before.url !== after.url) invalid();
    } else if (kind === 'update') {
      if (before.parent !== after.parent) invalid();
    } else invalid();
  }
  return { folders, existingURLs };
}

export async function applyOperations(bookmarks, side, initial, message, authorize = () => {}) {
  const roots = checkRoots(initial, await discoverRoots(bookmarks, side), message);
  const { folders, existingURLs } = validateOperations(message.operations, side, roots);
  const rootIDs = new Set(roots.values());
  const ids = new Map();
  const resolve = value => roots.get(value) ?? ids.get(value) ?? value;
  const get = async id => {
    if (!realID(id) || id === rootID(side) || rootIDs.has(id)) stale();
    const list = await bookmarks.get(id);
    if (list?.length !== 1 || list[0]?.id !== id || !syncable(list[0])) stale();
    return list[0];
  };
  // Following the live parent chain prevents a stale plan from modifying a
  // bookmark that has just moved to a different account or a local-only tree.
  async function checkParent(id, forbidden) {
    const seen = new Set([forbidden]);
    let current = id;
    while (!rootIDs.has(current)) {
      if (seen.has(current)) stale();
      seen.add(current);
      const parent = await get(current);
      if (!isFolder(parent)) stale();
      current = parent.parentId;
    }
  }
  const checkOriginal = async mark => {
    const node = await get(resolve(mark.id));
    if (node.parentId !== resolve(mark.parent) || node.title !== mark.title ||
        (node.url ?? null) !== (mark.url ?? null)) stale();
  };

  // Reject a protected move or deletion anywhere in this batch before starting
  // even an unrelated earlier operation. Do not trust a previous preview.
  if (folders.size) {
    authorize();
    const current = await readSnapshot(bookmarks, side, initial, message);
    const available = new Set(current.items.filter(mark => mark.url == null).map(mark => mark.id));
    const blocked = new Set(current.protectedFolders);
    for (const id of folders) {
      if (!available.has(id)) stale();
      if (blocked.has(id)) protectedFolder();
    }
  }
  for (const [id, url] of existingURLs) {
    authorize();
    if ((await get(id)).url !== url) canonicalURL();
  }

  // A move acts on every descendant. Recheck only the affected live subtree
  // just before moving, including children inserted since the batch preflight.
  const checkMove = async (id, before) => {
    const result = await bookmarks.getSubTree(id);
    const folder = result?.[0];
    if (result?.length !== 1 || folder?.id !== id || !isFolder(folder) ||
        folder.parentId !== resolve(before.parent) || folder.title !== before.title) stale();
    const pending = [folder];
    const visited = new Set();
    while (pending.length) {
      const node = pending.pop();
      if (!realID(node?.id) || visited.has(node.id)) stale();
      visited.add(node.id);
      if (!syncable(node)) protectedFolder();
      if (isFolder(node)) {
        if (!Array.isArray(node.children)) stale();
        for (const child of node.children) {
          if (child?.parentId !== node.id) stale();
          pending.push(child);
        }
      } else if (node.children != null) stale();
    }
  };

  for (const { kind, before, after } of message.operations) {
    authorize();
    checkRoots(initial, await discoverRoots(bookmarks, side), message);
    const id = resolve(before?.id);
    const from = resolve(before?.parent);
    const to = resolve(after?.parent);
    if (after) await checkParent(to, id);
    if (before && from !== to) await checkParent(from, id);
    if (before) await checkOriginal(before);
    if (kind === 'move' && before.url == null) await checkMove(id, before);
    if (kind === 'delete' && before.url == null) {
      const children = await bookmarks.getChildren(id);
      if (!Array.isArray(children) || children.length) {
        throw new BookmarkError('文件夹仍有内容，为避免误删已停止。请重新预览。');
      }
    }
    authorize(); // Re-check pairing immediately before each mutation.
    switch (kind) {
      case 'create': {
        const details = { parentId: to, title: after.title };
        if (after.url != null) details.url = after.url;
        const node = await bookmarks.create(details);
        if (!realID(node?.id) || node.parentId !== to) stale();
        ids.set(after.id, node.id);
        break;
      }
      case 'move':
        await bookmarks.move(id, { parentId: to });
        break;
      case 'update': {
        const changes = { title: after.title };
        if (before.url !== after.url) changes.url = after.url;
        await bookmarks.update(id, changes);
        break;
      }
      case 'delete':
        // Both browser APIs refuse nonempty folders in remove(). Never recurse.
        await bookmarks.remove(id);
        break;
    }
  }
  checkRoots(initial, await discoverRoots(bookmarks, side), message);
  authorize();
  return Object.fromEntries(ids);
}
