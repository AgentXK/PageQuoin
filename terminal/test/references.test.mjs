import assert from 'node:assert/strict';
import {mkdtemp, mkdir, realpath, rm, symlink, writeFile} from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
import test from 'node:test';
import {createReferenceIndex} from '../src/references.mjs';

async function project(t) {
  const work = await realpath(await mkdtemp(path.join(os.tmpdir(), 'pagequoin-references-')));
  t.after(() => rm(work, {recursive: true, force: true}));
  const root = path.join(work, 'project');
  await mkdir(root);
  return {root, work};
}

test('ranks citation keys and searches BibTeX author, date, and title', async t => {
  const {root} = await project(t);
  const file = path.join(root, 'research.BIB');
  await writeFile(file, String.raw`
% @article{line-comment, year=2026}
@string(monthName = "December")
@comment{ Ignore the example @article{fake, title={Sample}} and field "quotes }
@Preamble{"@metadata{not-a-key}"}
@Article{smith, author={Smith, June}, year=2020}
@article{smith2024, title={A {nested} title, with "quotes"}, month=monthName}
@InProceedings(paper:β,
  author = {Jos{\'e} García and Soo Kim},
  date = "2026-02",
  title = "Observed (wake)" # { in {small ports}, by Smith},
  url = {https://example.invalid/@entry{inside-field}},
)
@book{o'brien, editor={O'Brien, Pat}, year=2025}
`);

  const references = createReferenceIndex(root);
  const keys = items => items.map(({text}) => text);
  assert.deepEqual(keys(await references.match({kind: 'citation', query: 'smith'})),
    ['smith', 'smith2024', 'paper:β']);
  assert.deepEqual(await references.match({kind: 'citation', query: 'JOSÉ 2026 WAKE'}), [{
    text: 'paper:β', label: 'paper:β', detail: 'Jose García and Soo Kim · 2026-02 · Observed (wake) in small ports, by Smith',
  }]);
  assert.deepEqual(keys(await references.match({kind: 'citation', query: '', excludedKeys: new Set(['smith'])})),
    ["o'brien", 'paper:β', 'smith2024']);
  assert.deepEqual(keys(await references.match({kind: 'citation', query: 'O\'Brien 2025'})), ["o'brien"]);

  const manyKeys = Array.from({length: 150}, (_, index) => `live${index}`);
  const openSources = new Map([[file, manyKeys.map(key => `@misc{${key}, year=2026}`).join('\n')]]);
  const liveKeys = keys(await references.match({kind: 'citation', query: '', openSources}));
  assert.deepEqual(new Set(liveKeys), new Set(manyKeys));
});

test('finds cross-reference labels across project files and uses unsaved buffers', async t => {
  const {root, work} = await project(t);
  for (const folder of ['chapters', '.cache', 'node_modules']) await mkdir(path.join(root, folder));
  const main = path.join(root, 'main.tex');
  const chapter = path.join(root, 'chapters', 'chapter.ltx');
  await writeFile(main, String.raw`
% \label{hidden-comment}
\\label{escaped-command}
\verb*|\label{literal-inline}|
\lstinline[caption={text ] bracket}]!\label{literal-listing}!
\lstinline{\label{literal-listing-first}\label{literal-listing-second}}
\begin{minted}{tex}
\label{literal-environment}
\end  {minted}
\label{sec:intro}
\label % before argument
  {eq:公式}
\% \label{sec:after-percent}
\label{invalid key}
\label{same:label}
`);
  await writeFile(chapter, '\\label{sec:old}\n\\label{same:label}');
  await writeFile(path.join(root, '.cache', 'hidden.tex'), '\\label{hidden-folder}');
  await writeFile(path.join(root, 'node_modules', 'library.tex'), '\\label{hidden-module}');
  await mkdir(path.join(work, 'other'));
  await writeFile(path.join(work, 'other', 'outside.tex'), '\\label{outside}');
  await symlink(path.join(work, 'other'), path.join(root, 'linked'), 'junction');
  if (process.platform !== 'win32') await symlink(path.join(work, 'other', 'outside.tex'), path.join(root, 'linked.tex'));

  const index = createReferenceIndex(root);
  const keys = items => items.map(({text}) => text);
  const options = {kind: 'label', openSources: new Map([[chapter, '\\label{sec:live}\n\\label{same:label}']]), currentFile: main};
  const items = await index.match(options);
  assert.deepEqual(new Set(keys(items)), new Set(['sec:intro', 'eq:公式', 'sec:after-percent', 'same:label', 'sec:live']));
  assert.equal(items.filter(item => item.text === 'same:label').length, 1);
  assert.equal(items.find(item => item.text === 'same:label').detail, 'main.tex');
  assert.deepEqual(await index.match({...options, query: 'sec:li'}), [{
    text: 'sec:live', label: 'sec:live', detail: 'chapters/chapter.ltx',
  }]);
  assert.deepEqual(keys(await index.match({...options, openSources: new Map(), query: 'old'})), ['sec:old']);
});

test('handles existing project encodings, large manuscripts, and stale concurrent requests', async t => {
  const {root} = await project(t);
  const file = path.join(root, 'main.tex');
  await writeFile(file, 'x'.repeat(3 * 1024 * 1024) + '\n\\label{previous}');
  await writeFile(path.join(root, 'unicode.tex'), Buffer.concat([
    Buffer.from([0xff, 0xfe]), Buffer.from('\\label{fig:字}', 'utf16le'),
  ]));
  const index = createReferenceIndex(root);
  const [stale, current] = await Promise.all([
    index.match({kind: 'label', isCurrent: () => false}),
    index.match({kind: 'label', query: 'previous'}),
  ]);
  assert.deepEqual(stale, []);
  assert.equal(current[0].text, 'previous');
  assert.equal((await index.match({kind: 'label', query: 'fig:字'}))[0].text, 'fig:字');

  await writeFile(file, '\\label{new-from-disk}');
  await delay(1020);
  assert.deepEqual((await index.match({kind: 'label'})).map(({text}) => text), ['fig:字', 'new-from-disk']);
});
