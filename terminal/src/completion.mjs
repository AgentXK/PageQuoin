// Keep these command and environment names aligned with the desktop catalog.
const commands = [...new Set((
  'documentclass usepackage begin end section subsection subsubsection chapter paragraph subparagraph ' +
  'title author date maketitle tableofcontents label ref pageref eqref autoref cref Cref nameref cite citep citet ' +
  'textcite parencite autocite footcite citeauthor citeyear bibliography bibliographystyle addbibresource printbibliography ' +
  'textbf textit texttt textsc textsf textsl textrm textup textnormal emph underline footnote footnotemark ' +
  'item caption captionof centering includegraphics graphicspath input include includeonly ' +
  'frac dfrac tfrac sqrt overline underline widehat widetilde operatorname mathbf mathrm mathcal mathbb ' +
  'mathsf mathit text mbox ensuremath boldsymbol left right middle limits nolimits substack ' +
  'appendix part index newcommand renewcommand providecommand DeclareMathOperator newenvironment ' +
  'renewenvironment newtheorem newcounter setcounter addtocounter setlength addtolength ' +
  'hspace vspace hfill vfill quad qquad smallskip medskip bigskip newpage clearpage pagebreak noindent ' +
  'newline linebreak raggedright raggedleft geometry href url verb LaTeX TeX ' +
  'alpha beta gamma delta epsilon varepsilon zeta eta theta vartheta iota kappa lambda mu nu xi pi varpi ' +
  'rho varrho sigma varsigma tau upsilon phi varphi chi psi omega Gamma Delta Theta Lambda Xi Pi Sigma Upsilon Phi Psi Omega ' +
  'sum prod int iint iiint oint infty partial nabla ell hbar forall exists nexists neg emptyset varnothing ' +
  'in notin ni subset subseteq supset supseteq cup cap bigcup bigcap setminus land lor ' +
  'times div cdot ast star circ bullet oplus otimes pm mp le leq ge geq ne neq equiv approx sim simeq cong propto ' +
  'to rightarrow leftarrow leftrightarrow mapsto Rightarrow Leftarrow Leftrightarrow longrightarrow longleftarrow ' +
  'uparrow downarrow hookrightarrow dots ldots cdots vdots ddots langle rangle lceil rceil lfloor rfloor ' +
  'mid parallel perp angle aleph prime dagger ddagger'
).split(' '))];

const environments = (
  'document abstract figure figure* table table* tabular tabular* tabularx longtable ' +
  'itemize enumerate description quote quotation verse center flushleft flushright ' +
  'minipage multicols equation equation* align align* aligned gather gather* multline multline* ' +
  'split cases array matrix pmatrix bmatrix Bmatrix vmatrix Vmatrix ' +
  'theorem lemma proof definition proposition corollary example ' +
  'frame columns column block alertblock tikzpicture listing lstlisting verbatim'
).split(' ');

const citationCommands = new Set([
  'cite', 'citep', 'citet', 'citealt', 'citealp', 'citeauthor', 'citeyear', 'citeyearpar',
  'parencite', 'textcite', 'autocite', 'footcite', 'nocite', 'smartcite', 'supercite', 'fullcite', 'notecite',
]);
const referenceCommands = new Set(['ref', 'pageref', 'eqref', 'autoref', 'cref', 'cpageref', 'nameref', 'vref', 'vpageref']);
const literalEnvironments = new Set([
  'verbatim', 'verbatim*', 'Verbatim', 'BVerbatim', 'LVerbatim', 'lstlisting',
  'minted', 'comment', 'filecontents', 'filecontents*',
]);
const referenceLookback = 2048;

function skipReferenceTrivia(text, start) {
  const trivia = /(?:\s|%[^\n]*)*/y;
  trivia.lastIndex = start;
  trivia.exec(text);
  return trivia.lastIndex;
}

function endOfOptionalNote(text, start) {
  let braces = 0;
  for (let position = start + 1; position < text.length; position++) {
    const character = text[position];
    if (character === '\\') position++;
    else if (character === '%') {
      position = text.indexOf('\n', position + 1);
      if (position === -1) return text.length;
    } else if (character === '{') braces++;
    else if (character === '}' && braces) braces--;
    else if (character === ']' && !braces) return position + 1;
  }
  return text.length;
}

function isCodeAt(line, anchor) {
  const tokens = /\\(?:[A-Za-z@]+|.)?|%/gu;
  for (let match = tokens.exec(line); match; match = tokens.exec(line)) {
    if (match.index >= anchor) return true;
    const [token] = match;
    const after = match.index + token.length;
    if (token === '%' || after > anchor) return false;
    const listing = token === '\\lstinline';
    if (token !== '\\verb' && !listing) continue;

    let start = after + Number(line[after] === '*');
    if (listing && line[start] === '[') start = endOfOptionalNote(line, start);
    if (anchor < start) return false;
    const code = line.codePointAt(start);
    if (code === undefined) continue;
    const delimiter = String.fromCodePoint(code);
    if (/\s/u.test(delimiter)) continue;
    const close = line.indexOf(listing && delimiter === '{' ? '}' : delimiter, start + delimiter.length);
    if (close === -1 || anchor <= close) return false;
    tokens.lastIndex = close + delimiter.length;
  }
  return true;
}

function isReferenceCodeAt(text, anchor) {
  const start = anchor ? text.lastIndexOf('\n', anchor - 1) + 1 : 0;
  const end = text.indexOf('\n', anchor);
  return isCodeAt(text.slice(start, end === -1 ? text.length : end), anchor - start);
}

function isInLiteralEnvironment(text, anchor) {
  // Check nearby environments without reparsing a large manuscript on each keystroke.
  const start = Math.max(0, anchor - 8192);
  const window = text.slice(start, anchor);
  let active = null;
  for (const match of window.matchAll(/\\(begin|end)\s*\{([A-Za-z*]+)\}/g)) {
    const [, action, environment] = match;
    if (active) {
      if (action === 'end' && environment === active) active = null;
    } else if (action === 'begin' && literalEnvironments.has(environment) &&
        isReferenceCodeAt(text, start + match.index)) {
      active = environment;
    }
  }
  return active !== null;
}

function maskComments(text) {
  return text.replace(/%[^\r\n]*/g, comment => ' '.repeat(comment.length));
}

function findReferenceArgument(text, cursor) {
  const lower = Math.max(0, cursor - referenceLookback);
  const before = text.slice(lower, cursor);
  for (const match of before.matchAll(/\\([A-Za-z]+)\*?/g)) {
    const name = match[1].toLowerCase();
    const kind = citationCommands.has(name) ? 'citation' : referenceCommands.has(name) ? 'label' : null;
    if (!kind) continue;

    let opening = skipReferenceTrivia(before, match.index + match[0].length);
    for (let notes = 0; notes < 2 && before[opening] === '['; notes++) {
      opening = skipReferenceTrivia(before, endOfOptionalNote(before, opening));
    }
    if (before[opening] !== '{') continue;
    const left = maskComments(before.slice(opening + 1));
    if (/[{}]/u.test(left)) continue;
    const anchor = lower + match.index;
    if (isReferenceCodeAt(text, anchor) && !isInLiteralEnvironment(text, anchor)) {
      return {kind, left, argumentStart: lower + opening + 1};
    }
  }
  return null;
}

export function referenceCompletion(text, cursor) {
  if (!Number.isInteger(cursor) || cursor <= 0 || cursor > text.length) return null;
  const argument = findReferenceArgument(text, cursor);
  if (!argument || !isReferenceCodeAt(text, cursor)) return null;
  const {kind, left, argumentStart} = argument;
  const comma = left.lastIndexOf(',');
  const part = left.slice(comma + 1);
  let start = argumentStart + comma + 1 + part.length - part.trimStart().length;
  const query = text.slice(start, cursor).trimEnd();
  if (/[\\%#\p{Cc}]/u.test(query)) return null;

  const right = text.slice(cursor, cursor + referenceLookback);
  const suffix = /^[^,\s{}\\%#\p{Cc}]*/u.exec(right)[0];
  let end = cursor + suffix.length;
  // A caret before the padding of an existing key still replaces that key.
  if (!query && !suffix) {
    const paddedKey = /^(\s+)([^,\s{}\\%#\p{Cc}]+)/u.exec(right);
    if (paddedKey) {
      start = cursor + paddedKey[1].length;
      end = start + paddedKey[2].length;
    }
  }
  const remaining = maskComments(right).split(/[{}\\#]/, 1)[0];
  const keys = [...left.slice(0, Math.max(0, comma)).split(','), ...remaining.split(',').slice(1)];
  const excludedKeys = [...new Set(keys.map(key => key.trim()).filter(key => /^[^\s\\{}%#\p{Cc}]+$/u.test(key)))];
  return {kind, query, start, end, excludedKeys};
}

export function latexCompletions(line, column) {
  if (!Number.isInteger(column) || column <= 0 || column > line.length) return null;
  const lower = Math.max(0, column - 96);
  const before = line.slice(lower, column);
  const environment = /\\(?:begin|end)[ \t]*\{([A-Za-z0-9*@-]{0,64})$/.exec(before);
  const match = environment ?? /\\([A-Za-z@]{0,64})$/.exec(before);
  if (!match) return null;
  const anchor = lower + match.index;
  if (!isCodeAt(line, anchor)) return null;

  const prefix = match[1];
  const start = environment ? column - prefix.length : anchor;
  const suffix = environment ? /[A-Za-z0-9*@-]*/y : /[A-Za-z@]*/y;
  suffix.lastIndex = column;
  suffix.exec(line);
  const end = suffix.lastIndex;
  const items = [];
  for (const name of environment ? environments : commands) {
    if (!name.startsWith(prefix)) continue;
    const text = environment ? name : '\\' + name;
    if (end === column && line.slice(start, end) === text) continue;
    items.push({label: text, text});
  }
  return items.length ? {start, end, items} : null;
}
