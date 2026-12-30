import test from 'node:test';
import assert from 'node:assert/strict';
import { BookmarkError, RootsChanged, applyOperations, discoverRoots, readSnapshot, safeBookmarkURL } from '../shared/bookmarks.js';
import { fixture, scopes } from './fixtures.mjs';

const changes = side => {
  const folder = { id: '@new.a', parent: '@other', title: '文档' };
  const link = { id: '@new.b', parent: folder.id, title: '工作', url: 'https://docs.example.test/' };
  const old = { id: '7', parent: '@bar', title: '公开网页', url: 'http://example.test/' };
  const moved = { ...old, parent: folder.id };
  return { ...scopes[side], operations: [
    { id: 'create-a', side, kind: 'create', after: folder },
    { id: 'create-b', side, kind: 'create', after: link },
    { id: 'move', side, kind: 'move', before: old, after: moved },
    { id: 'update', side, kind: 'update', before: moved, after: { ...moved, title: '新标题' } },
    { id: 'remove', side, kind: 'delete', before: { ...link } }
  ] };
};

for (const side of ['chrome', 'zen']) {
  test(side + ' exposes root metadata before pairing without requesting the tree', async () => {
    const { bookmarks, calls } = fixture(side);
    const roots = await discoverRoots(bookmarks, side);
    assert.deepEqual(calls, ['children:' + (side === 'chrome' ? '0' : 'root________')]);
    assert.deepEqual(roots.map(n => n.kind), side === 'chrome' ? ['bar', 'other', 'bar'] : ['bar', 'other']);
    assert.equal(roots[0].id, scopes[side].bar);
    assert.equal(roots[0].syncing, false);
    if (side === 'chrome') assert.equal(roots[2].syncing, true);
  });

  test(side + ' maps selected trees and reports only IDs for all exclusions', async () => {
    const { bookmarks } = fixture(side);
    const initial = await discoverRoots(bookmarks, side);
    const { items, excluded } = await readSnapshot(bookmarks, side, initial, scopes[side]);
    assert.deepEqual(items.map(m => [m.id, m.parent]).sort(), [['4', '@bar'], ['5', '4'], ['7', '@bar']]);
    assert.deepEqual(items.find(m => m.id === '4'), { id: '4', parent: '@bar', title: '站点' });
    assert.equal(items.find(m => m.id === '5').url, 'https://example.test/path#label');
    const expected = side === 'chrome' ? ['3','6','8','10','11','12','13'] : ['6','8','9','10','menu________'];
    assert.deepEqual(excluded.sort(), expected.sort());
    const onlyOther = await readSnapshot(bookmarks, side, initial, { other: scopes[side].other });
    assert.deepEqual(onlyOther.items, []);
    assert(onlyOther.excluded.includes('5'));
    assert(!JSON.stringify(onlyOther).includes('example.test'));
  });

  test(side + ' refuses incomplete or stale root identities without returning an empty tree', async () => {
    const { bookmarks, roots, writes } = fixture(side);
    const initial = await discoverRoots(bookmarks, side);
    await assert.rejects(readSnapshot(bookmarks, side, initial, {}), BookmarkError);
    await assert.rejects(readSnapshot(bookmarks, side, initial, { bar: scopes[side].other }), RootsChanged);
    if (side === 'chrome') roots[0].syncing = true;
    else roots.shift();
    await assert.rejects(readSnapshot(bookmarks, side, initial, scopes[side]), RootsChanged);
    await assert.rejects(applyOperations(bookmarks, side, initial, changes(side)), RootsChanged);
    assert.deepEqual(writes, []);
  });

  test(side + ' sequential writes resolve temporary parents and verify each before value', async () => {
    const { bookmarks, writes } = fixture(side);
    const initial = await discoverRoots(bookmarks, side);
    const ids = await applyOperations(bookmarks, side, initial, changes(side));
    assert.deepEqual(ids, { '@new.a': '100', '@new.b': '101' });
    assert.deepEqual(writes, ['create:100','create:101','move:7','update:7','delete:101']);
    const snapshot = await readSnapshot(bookmarks, side, initial, scopes[side]);
    assert.deepEqual(snapshot.items.find(m => m.id === '7'), {
      id: '7', parent: '100', title: '新标题', url: 'http://example.test/'
    });
    assert.equal(snapshot.items.find(m => m.id === '100').parent, '@other');
    assert(!snapshot.items.some(m => m.id === '101'));
  });
}

test('scope validation rejects duplicate IDs, incomplete folders and bad parent chains', async () => {
  for (const alter of [nodes => { nodes.get('5').id = '4'; }, nodes => { delete nodes.get('4').children; },
                       nodes => { nodes.get('7').parentId = '4'; }]) {
    const { bookmarks, nodes } = fixture();
    const initial = await discoverRoots(bookmarks, 'chrome');
    alter(nodes);
    await assert.rejects(readSnapshot(bookmarks, 'chrome', initial, scopes.chrome), BookmarkError);
  }
});

test('invalid batch never partially writes earlier valid operations', async () => {
  for (const mutation of [
    operation => { operation.side = 'zen'; },
    operation => { operation.after.url = 'data:text/html,test'; },
    operation => { operation.after.url = 'https://alice:pass@example.test/'; },
    operation => { operation.after.parent = '@new.missing'; },
    operation => { operation.after.parent = '2'; },
    operation => { operation.after.id = '@new.a'; }
  ]) {
    const { bookmarks, writes } = fixture();
    const list = changes('chrome');
    mutation(list.operations[1]);
    const initial = await discoverRoots(bookmarks, 'chrome');
    await assert.rejects(applyOperations(bookmarks, 'chrome', initial, list), BookmarkError);
    assert.equal(writes.length, 0);
  }
});

test('never delete a changed item, a nonempty folder, an excluded item or a node moved out of scope', async () => {
  for (const before of [
    { id: '7', parent: '@bar', title: '原先的标题', url: 'http://example.test/' },
    { id: '4', parent: '@bar', title: '站点' },
    { id: '6', parent: '4', title: '特殊协议', url: 'about:blank' },
    { id: '10', parent: '3', title: '仅保留编号', url: 'https://local-only.example.test/' },
    { id: '1', parent: '@bar', title: '工具栏' }
  ]) {
    const { bookmarks, writes } = fixture();
    const initial = await discoverRoots(bookmarks, 'chrome');
    const message = { ...scopes.chrome, operations: [{ id: 'drop', side: 'chrome', kind: 'delete', before }] };
    await assert.rejects(applyOperations(bookmarks, 'chrome', initial, message), BookmarkError);
    assert.equal(writes.length, 0);
  }
});

test('per-write checks stop after account, live parent or authorization changes', async () => {
  for (const cause of ['account', 'parent', 'pair']) {
    const { bookmarks, nodes, writes } = fixture();
    const initial = await discoverRoots(bookmarks, 'chrome');
    const create = bookmarks.create;
    bookmarks.create = async details => {
      const node = await create(details);
      if (cause === 'account') nodes.get('1').syncing = true;
      if (cause === 'parent') nodes.get(node.id).parentId = '3';
      return node;
    };
    const authorize = () => { if (cause === 'pair' && writes.length) throw new Error('Unpaired'); };
    await assert.rejects(applyOperations(bookmarks, 'chrome', initial, changes('chrome'), authorize));
    assert.deepEqual(writes, ['create:100']);
  }
});

test('the URL scope permits only HTTP(S) without embedded credentials', () => {
  for (const url of ['http://example.test', 'https://例子.测试/路径#片段']) assert(safeBookmarkURL(url));
  for (const url of ['ftp://example.test/', 'data:,a', 'javascript:void(0)', 'https:example.test',
                     'https://alice@example.test/', 'https://a:b@example.test/', 'https://@example.test',
                     'https://example.test\\path', 'https:///example.test', 'https://', null]) {
    assert.equal(safeBookmarkURL(url), false);
  }
});

const folderOperation = (side, kind) => {
  const before = { id: '4', parent: '@bar', title: '站点' };
  const operation = { id: 'act-on-4', side, kind, before };
  if (kind === 'move') operation.after = { ...before, parent: '@other' };
  return operation;
};
const excludedChild = { id: 'local', title: '只在本机', url: 'file:///private/example.txt' };

for (const side of ['chrome', 'zen']) {
  test(side + ' protects every selected ancestor of local-only, separator and managed descendants by ID', async () => {
    for (const excluded of [excludedChild, { id: 'sep', title: '', type: 'separator' },
                            { id: 'admin', title: '本机策略', unmodifiable: 'managed', children: [] }]) {
      const { bookmarks, nodes } = fixture(side);
      const initial = await discoverRoots(bookmarks, side);
      const parent = nodes.get('4');
      parent.children = [{
        id: 'A', title: 'A', parentId: parent.id, children: [{
          id: 'B', title: 'B', parentId: 'A', children: [{ ...excluded, parentId: 'B' }]
        }]
      }];
      const full = await readSnapshot(bookmarks, side, initial, scopes[side]);
      assert.deepEqual(full.protectedFolders.sort(), ['4', 'A', 'B']);
      assert(full.excluded.includes(excluded.id));
      assert(!JSON.stringify(full).includes('file:///private'));
      const partial = await readSnapshot(bookmarks, side, initial, { other: scopes[side].other });
      assert.deepEqual(partial.protectedFolders, []);
    }
  });

  test(side + ' refuses the entire batch when a later directory move or deletion contains an excluded child', async () => {
    for (const kind of ['move', 'delete']) {
      const { bookmarks, writes } = fixture(side);
      const initial = await discoverRoots(bookmarks, side);
      const first = changes(side).operations[0];
      const message = { ...scopes[side], operations: [first, folderOperation(side, kind)] };
      await assert.rejects(applyOperations(bookmarks, side, initial, message), /未同步/);
      assert.deepEqual(writes, []);
    }
  });

  test(side + ' checks the live folder again after a clean preflight, blocking children inserted mid-batch', async () => {
    for (const kind of ['move', 'delete']) {
      const { bookmarks, nodes, writes } = fixture(side);
      nodes.get('4').children = [];
      const initial = await discoverRoots(bookmarks, side);
      const first = changes(side).operations[0];
      const original = bookmarks.create;
      bookmarks.create = async details => {
        const created = await original(details);
        nodes.get('4').children.push({ ...excludedChild, parentId: '4' });
        return created;
      };
      const message = { ...scopes[side], operations: [first, folderOperation(side, kind)] };
      await assert.rejects(applyOperations(bookmarks, side, initial, message), BookmarkError);
      assert.deepEqual(writes, ['create:100']);
      assert.equal(nodes.get('4').parentId, scopes[side].bar);
    }
  });

  test(side + ' permits safe folder moves and empty deletions and ordinary title edits of protected folders', async () => {
    for (const kind of ['move', 'delete', 'update']) {
      const { bookmarks, nodes, writes } = fixture(side);
      const initial = await discoverRoots(bookmarks, side);
      const operation = folderOperation(side, kind);
      if (kind === 'delete') nodes.get('4').children = [];
      if (kind === 'move') nodes.get('4').children = [nodes.get('5')];
      if (kind === 'update') operation.after = { ...operation.before, title: '新标题' };
      await applyOperations(bookmarks, side, initial, { ...scopes[side], operations: [operation] });
      assert.deepEqual(writes, [kind + ':4']);
    }
  });
}

test('noncanonical new and changed URLs fail before earlier writes, with an actionable private error', async () => {
  for (const url of ['https://example.test', 'https://EXAMPLE.test/', 'https://例子.测试/路径',
                     'https://example.test:443/', 'https://example.test/a/../b', 'https://example.test/a b']) {
    for (const kind of ['create', 'update']) {
      const { bookmarks, writes } = fixture();
      const initial = await discoverRoots(bookmarks, 'chrome');
      const operations = changes('chrome').operations.slice(0, 2);
      if (kind === 'create') operations[1].after.url = url;
      else {
        const before = { id: '7', parent: '@bar', title: '公开网页', url: 'http://example.test/' };
        operations[1] = { id: 'edit', side: 'chrome', kind, before, after: { ...before, url } };
      }
      await assert.rejects(applyOperations(bookmarks, 'chrome', initial, { ...scopes.chrome, operations }), error => {
        assert.match(error.message, /规范网址/);
        assert(!error.message.includes(url));
        return true;
      });
      assert.deepEqual(writes, []);
    }
  }
});

test('a noncanonical browser URL may be left untouched only if the existing value matches verbatim', async () => {
  for (const same of [true, false]) {
    const { bookmarks, nodes, writes } = fixture();
    const initial = await discoverRoots(bookmarks, 'chrome');
    const before = { id: '7', parent: '@bar', title: '公开网页', url: 'http://example.test' };
    if (same) nodes.get('7').url = before.url;
    const operation = { id: 'edit', side: 'chrome', kind: 'update', before, after: { ...before, title: '改名' } };
    const operations = [changes('chrome').operations[0], operation];
    const result = applyOperations(bookmarks, 'chrome', initial, { ...scopes.chrome, operations });
    if (same) {
      await result;
      assert.deepEqual(writes, ['create:100', 'update:7']);
      assert.equal(nodes.get('7').url, before.url);
    } else {
      await assert.rejects(result, /规范网址/);
      assert.deepEqual(writes, []);
    }
  }
});
