import {lstat} from 'node:fs/promises';
import path from 'node:path';
import {isTeX, listProjectFiles, projectPath, readDocument} from './files.mjs';

const fileByteLimit = 32 * 1024 * 1024;
const projectByteLimit = 64 * 1024 * 1024;
const fileLimit = 1024;
const entryLimit = 20_000;
const scanInterval = 1000;
const isBib = file => /\.bib$/i.test(file);
const validKey = key => key.length > 0 && key.length <= 300 && !/[\s\\{}#%,\p{Cc}]/u.test(key);
const order = new Intl.Collator(undefined, {numeric: true});
const literalEnvironments = new Set([
  'verbatim', 'verbatim*', 'Verbatim', 'BVerbatim', 'LVerbatim', 'lstlisting',
  'minted', 'comment', 'filecontents', 'filecontents*',
]);
const ignoredBibTypes = new Set(['comment', 'preamble', 'string']);
const bibMetadata = new Set(['author', 'editor', 'year', 'date', 'title']);

function lineEnd(source, start) {
  const newline = source.indexOf('\n', start);
  return newline < 0 ? source.length : newline;
}

function skipTrivia(source, start, end = source.length) {
  while (start < end) {
    if (source[start] === '%') start = Math.min(end, lineEnd(source, start));
    else if (/\s/u.test(source[start])) start++;
    else break;
  }
  return start;
}

function skipListingGroup(source, start, end, closing) {
  let braces = 0;
  for (let index = start + 1; index < end; index++) {
    if (source[index] === closing && braces === 0) return index + 1;
    switch (source[index]) {
      case '\\': index++; break;
      case '{': braces++; break;
      case '}': if (braces > 0) braces--; break;
    }
  }
  return end;
}

function skipInlineLiteral(source, start, listing) {
  const end = lineEnd(source, start);
  if (source[start] === '*') start++;
  if (listing && source[start] === '[') start = skipListingGroup(source, start, end, ']');
  if (start >= end || /\s/u.test(source[start])) return start;
  if (listing && source[start] === '{') return skipListingGroup(source, start, end, '}');
  const delimiter = String.fromCodePoint(source.codePointAt(start));
  const stop = source.indexOf(delimiter, start + delimiter.length);
  return stop < 0 ? end : Math.min(end, stop + delimiter.length);
}

function* latexLabels(source, detail) {
  const tokens = /\\([A-Za-z@]+|[\s\S])|%[^\n]*/g;
  const environment = /\{\s*([A-Za-z*]+)\s*\}/y;
  const argument = /\{([^{}]*)\}/y;
  for (let token = tokens.exec(source); token; token = tokens.exec(source)) {
    const command = token[1];
    if (command === 'verb' || command === 'lstinline') {
      tokens.lastIndex = skipInlineLiteral(source, tokens.lastIndex, command === 'lstinline');
    } else if (command === 'begin') {
      environment.lastIndex = skipTrivia(source, tokens.lastIndex);
      const name = environment.exec(source)?.[1];
      if (!literalEnvironments.has(name)) continue;
      const closing = new RegExp('\\\\end\\s*\\{\\s*' + name.replace('*', '\\*') + '\\s*\\}', 'g');
      closing.lastIndex = environment.lastIndex;
      tokens.lastIndex = closing.test(source) ? closing.lastIndex : source.length;
    } else if (command === 'label') {
      argument.lastIndex = skipTrivia(source, tokens.lastIndex);
      const key = argument.exec(source)?.[1].trim();
      if (!key || !validKey(key)) continue;
      tokens.lastIndex = argument.lastIndex;
      yield {key, detail};
    }
  }
}

// BibTeX records may use parentheses or braces. Quotes and comments delimit fields at the outer level.
function bibRecordEnd(source, start, closing, rawComment) {
  let braces = 0;
  let quoted = false;
  for (let index = start; index < source.length; index++) {
    const character = source[index];
    if (character === '\\') index++;
    else if (braces === 0 && !quoted && character === closing) return index;
    else if (character === '{') braces++;
    else if (character === '}' && braces > 0) braces--;
    else if (!rawComment && braces === 0 && character === '"') quoted = !quoted;
    else if (!rawComment && braces === 0 && !quoted && character === '%') index = lineEnd(source, index);
  }
  return -1;
}

function bibAtom(source, start, end) {
  const opening = source[start];
  if (opening !== '{' && opening !== '"') {
    let stop = start;
    while (stop < end && !/[\s,#%{}"]/u.test(source[stop])) stop++;
    return stop === start ? null : {text: source.slice(start, stop), end: stop};
  }

  let braces = 0;
  const closing = opening === '{' ? '}' : '"';
  for (let index = start + 1; index < end; index++) {
    const character = source[index];
    if (character === '\\') index++;
    else if (!braces && character === closing) return {text: source.slice(start + 1, index), end: index + 1};
    else if (character === '{') braces++;
    else if (character === '}' && braces > 0) braces--;
  }
  return null;
}

function plainMetadata(value) {
  return value.replace(/\\(?:['"\u0060^~=.]|[cuvHkbd](?=[\s{]))/g, '')
    .replace(/[{}]/g, '').replace(/[\s~]+/g, ' ').trim();
}

function readBibMetadata(source, start, end) {
  const fieldName = /[A-Za-z0-9_:-]+/y;
  const fields = new Map();
  let position = start;
  while ((position = skipTrivia(source, position, end)) < end) {
    if (source[position] === ',') {
      position++;
      continue;
    }
    fieldName.lastIndex = position;
    const field = fieldName.exec(source)?.[0].toLowerCase();
    if (!field) break;
    position = skipTrivia(source, fieldName.lastIndex, end);
    if (source[position] !== '=') break;
    let value = '';
    do {
      const atom = bibAtom(source, skipTrivia(source, position + 1, end), end);
      if (!atom) return fields;
      position = skipTrivia(source, atom.end, end);
      if (bibMetadata.has(field) && value.length < 600) value += atom.text.slice(0, 600 - value.length);
    } while (position < end && source[position] === '#');
    if (value) fields.set(field, plainMetadata(value));
  }
  return fields;
}

function* bibliographyKeys(source, fileDetail) {
  const records = /%[^\n]*|@([A-Za-z][\w-]*)\s*([{(])/g;
  for (let record = records.exec(source); record; record = records.exec(source)) {
    if (!record[1]) continue;
    const type = record[1].toLowerCase();
    const start = records.lastIndex;
    const end = bibRecordEnd(source, start, record[2] === '{' ? '}' : ')', type === 'comment');
    if (end < 0) break;
    records.lastIndex = end + 1;
    if (ignoredBibTypes.has(type)) continue;

    const keyStart = skipTrivia(source, start, end);
    let keyEnd = keyStart;
    while (keyEnd < end && !/[\s,%]/u.test(source[keyEnd])) keyEnd++;
    const key = source.slice(keyStart, keyEnd);
    const fieldsStart = skipTrivia(source, keyEnd, end);
    if (!validKey(key) || /[="@()]/.test(key) || (fieldsStart < end && source[fieldsStart] !== ',')) continue;

    const fields = readBibMetadata(source, fieldsStart, end);
    const detail = [fields.get('author') || fields.get('editor'), fields.get('year') || fields.get('date'),
      fields.get('title')].filter(Boolean).join(' · ');
    yield {key, detail: detail || fileDetail};
  }
}

function fold(value) {
  return value.normalize('NFKD').replace(/\p{M}/gu, '').toLowerCase();
}

function relativeVisiblePath(root, file) {
  const relative = path.relative(root, file);
  const parts = relative.split(path.sep);
  if (path.isAbsolute(relative) || parts.some(part => !part || part.startsWith('.') || part === 'node_modules')) return null;
  return parts.join('/');
}

function parseEntries(source, kind, detail) {
  const entries = [];
  const records = kind === 'citation' ? bibliographyKeys(source, detail) : latexLabels(source, detail);
  for (const record of records) {
    const {key, detail} = record;
    entries.push({key, detail, foldedKey: fold(key), searchable: fold(key + ' ' + detail)});
    if (entries.length === entryLimit) break;
  }
  return entries;
}

function diskVersion(info) {
  return [info.dev, info.ino, info.size, info.ctimeMs, info.mtimeMs].join(':');
}

async function scanDisk(root, kind, qualifies, previous) {
  const files = await listProjectFiles(root, qualifies, {entryLimit: 12_000});
  const snapshots = new Map();
  let bytesLeft = projectByteLimit;
  let indexedEntries = 0;
  let visited = 0;
  for (const file of files) {
    if (++visited > fileLimit || indexedEntries >= entryLimit || bytesLeft <= 0) break;
    try {
      if (await projectPath(root, file) !== file) continue;
      const info = await lstat(file);
      if (!info.isFile() || info.size > Math.min(fileByteLimit, bytesLeft)) continue;
      const cached = previous.get(file);
      const version = diskVersion(info);
      if (cached?.version === version) {
        snapshots.set(file, cached);
        bytesLeft -= info.size;
        indexedEntries += cached.entries.length;
        continue;
      }
      const {bytes, text} = await readDocument(file, {noFollow: true});
      if (bytes.length > bytesLeft) continue;
      const entries = parseEntries(text, kind, relativeVisiblePath(root, file));
      snapshots.set(file, {version, entries});
      bytesLeft -= bytes.length;
      indexedEntries += entries.length;
    } catch {
      // A missing, changed, or unreadable project file should not prevent other suggestions.
    }
  }
  return snapshots;
}

export function createReferenceIndex(root) {
  const sources = {citation: isBib, label: isTeX};
  const indexes = new Map(Object.keys(sources).map(kind => [kind, {
    scannedAt: -Infinity, disk: new Map(), open: new Map(), pending: null,
  }]));

  function refreshDisk(kind, index) {
    if (index.pending) return index.pending;
    if (performance.now() - index.scannedAt < scanInterval) return index.disk;
    index.pending = scanDisk(root, kind, sources[kind], index.disk).catch(() => new Map()).then(disk => {
      index.disk = disk;
      index.scannedAt = performance.now();
      index.pending = null;
      return disk;
    });
    return index.pending;
  }

  return {
    async match({kind, query = '', openSources = new Map(), currentFile, excludedKeys = [], isCurrent = () => true}) {
      const index = indexes.get(kind);
      if (!index) return [];
      const disk = await refreshDisk(kind, index);
      if (!isCurrent()) return [];
      const files = [...new Set([...disk.keys(), ...openSources.keys()])]
        .sort((a, b) => Number(b === currentFile) - Number(a === currentFile) ||
          Number(openSources.has(b)) - Number(openSources.has(a)) || order.compare(a, b));

      const open = new Map();
      const excluded = new Set(excludedKeys);
      const groups = [[], [], []];
      const needle = fold(query.trim());
      const words = needle ? needle.split(/\s+/u) : [];
      let openBytesLeft = projectByteLimit;
      let entryCount = 0;
      for (const file of files) {
        if (entryCount >= entryLimit) break;
        let entries = disk.get(file)?.entries ?? [];
        if (openSources.has(file)) {
          const detail = relativeVisiblePath(root, file);
          if (!detail || !sources[kind](file)) continue;
          const source = openSources.get(file);
          const cached = index.open.get(file);
          const bytes = cached?.source === source ? cached.bytes : Buffer.byteLength(source);
          if (bytes > Math.min(fileByteLimit, openBytesLeft)) continue;
          openBytesLeft -= bytes;
          const snapshot = cached?.source === source ? cached : {source, bytes, entries: parseEntries(source, kind, detail)};
          open.set(file, snapshot);
          entries = snapshot.entries;
        }
        for (const entry of entries) {
          if (++entryCount > entryLimit) break;
          if (excluded.has(entry.key)) continue;
          excluded.add(entry.key);
          if (entry.foldedKey === needle) groups[0].push(entry);
          else if (entry.foldedKey.startsWith(needle)) groups[1].push(entry);
          else if (words.every(word => entry.searchable.includes(word))) groups[2].push(entry);
        }
      }
      index.open = open;
      return groups.flatMap(group => group.sort((a, b) => order.compare(a.key, b.key)))
        .map(({key, detail}) => ({text: key, label: key, detail}));
    },
  };
}
