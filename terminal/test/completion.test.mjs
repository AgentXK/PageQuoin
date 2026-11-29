import assert from 'node:assert/strict';
import test from 'node:test';
import {latexCompletions, referenceCompletion} from '../src/completion.mjs';

test('completes a command prefix and replaces a suffix at the caret', () => {
  assert.deepEqual(latexCompletions('先😊 \\seczzz{}', 8), {
    start: 4, end: 11, items: [{label: '\\section', text: '\\section'}],
  });
  assert.deepEqual(latexCompletions('\\alp', 4), {
    start: 0, end: 4, items: [{label: '\\alpha', text: '\\alpha'}],
  });
  assert.equal(latexCompletions('\\section', 8), null);
  assert.equal(latexCompletions('\\fra', 4).items[0].text, '\\frac');
});

test('returns command and environment matches past the first six candidates', () => {
  assert.equal(latexCompletions('\\', 1).items[6].text, '\\subsubsection');
  assert.equal(latexCompletions('\\text', 5).items[6].text, '\\textsl');
  assert.equal(latexCompletions('\\begin{', 7).items[6].text, 'tabular');
});

test('completes begin and end environment names without replacing braces', () => {
  const match = latexCompletions('  \\begin{aligzzz}', 13);
  assert.deepEqual(match, {
    start: 9, end: 16,
    items: [
      {label: 'align', text: 'align'},
      {label: 'align*', text: 'align*'},
      {label: 'aligned', text: 'aligned'},
    ],
  });
  assert.equal(latexCompletions('\\end {Bmat', 10).items[0].text, 'Bmatrix');
});

test('preserves plain text, escaped commands, comments and inline verbatim', () => {
  const values = ['section', '\\\\sec', '% \\sec', '\\\\% \\sec', '\\verb*|\\sec', '\\verb|\\sec|', '\\\\begin{ali'];
  for (const value of values) {
    assert.equal(latexCompletions(value, value.length), null);
  }
  assert.equal(latexCompletions('\\verb|%| \\sec', 13).items[0].text, '\\section');
  assert.equal(latexCompletions('\\% \\sec', 7).items[0].text, '\\section');
  assert.equal(latexCompletions('\\\\\\sec', 6).items[0].text, '\\section');
});

function refAt(source) {
  const cursor = source.indexOf('¦');
  return referenceCompletion(source.replace('¦', ''), cursor);
}

test('completes citation slots with optional notes and preserves the other keys', () => {
  const source = '😀 \\parencite*[see {list [A]}][p. 9]{first,\n  sm¦ith2024, last}';
  assert.deepEqual(refAt(source), {
    kind: 'citation', query: 'sm', start: source.indexOf('sm¦'), end: source.indexOf(', last') - 1,
    excludedKeys: ['first', 'last'],
  });
  const afterComment = '\\cite{first, % unused, and a }\n  María ¦García, third}';
  assert.deepEqual(refAt(afterComment), {
    kind: 'citation', query: 'María', start: afterComment.indexOf('María'), end: afterComment.indexOf(', third') - 1,
    excludedKeys: ['first', 'third'],
  });
});

test('matches label commands and preserves the braces and padding of an active key', () => {
  const source = '\\Cref{past,¦   sec:intro, next}';
  assert.deepEqual(refAt(source), {
    kind: 'label', query: '', start: source.indexOf('sec:intro') - 1, end: source.indexOf(', next') - 1,
    excludedKeys: ['past', 'next'],
  });
  assert.deepEqual(refAt('\\eqref{¦}'), {
    kind: 'label', query: '', start: 7, end: 7, excludedKeys: [],
  });
  assert.deepEqual(refAt('\\autocite{\n¦\n}'), {
    kind: 'citation', query: '', start: 11, end: 11, excludedKeys: [],
  });
});

test('does not offer references in closed arguments, comments, escaped commands or literal text', () => {
  for (const source of [
    '\\textbf{sec¦}', '\\cite[a¦]', '\\cite{used}¦', '\\\\ref{sec¦}', '% \\cite{Key¦}',
    '\\cite{old, % sk¦ip\n  new}', '\\verb|\\cite{no¦}|', '\\lstinline[language=TeX]|\\ref{no¦}|',
    '\\begin{verbatim}\n\\cite{no¦}\n\\end{verbatim}',
  ]) assert.equal(refAt(source), null, source);
  assert.equal(refAt('% \\begin{verbatim}\n\\cite{yes¦}').query, 'yes');
  assert.equal(refAt('\\begin{verbatim}\nexample\n\\end{verbatim}\n\\ref{yes¦}').query, 'yes');
  assert.equal(refAt('\\verb|\\cite{no}| \\cite{yes¦}').query, 'yes');
});
