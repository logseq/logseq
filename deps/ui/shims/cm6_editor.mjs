// CodeMirror 6 host adapter used by the OCaml editor lifecycle.
// The module is loaded lazily so the editor packages stay out of the main
// application chunk until a code editor is mounted.

import {
  EditorView,
  keymap,
  lineNumbers,
  highlightActiveLine,
  highlightActiveLineGutter,
  drawSelection,
  dropCursor,
  highlightSpecialChars,
} from "@codemirror/view";
import {EditorState, Compartment} from "@codemirror/state";
import {
  history,
  historyKeymap,
  defaultKeymap,
  indentWithTab,
  isolateHistory,
} from "@codemirror/commands";
import {
  bracketMatching,
  indentOnInput,
  indentUnit,
  syntaxHighlighting,
  LanguageDescription,
} from "@codemirror/language";
import {closeBrackets, closeBracketsKeymap} from "@codemirror/autocomplete";
import {languages} from "@codemirror/language-data";
import {tags, tagHighlighter} from "@lezer/highlight";

// CM5-style token classes keep the existing solarized/lsradix stylesheet
// useful while the implementation is CodeMirror 6.
const cmClassHighlighter = tagHighlighter([
  {tag: tags.link, class: "cm-link"},
  {tag: tags.heading, class: "cm-header"},
  {tag: tags.emphasis, class: "cm-em"},
  {tag: tags.strong, class: "cm-strong"},
  {tag: tags.keyword, class: "cm-keyword"},
  {tag: tags.atom, class: "cm-atom"},
  {tag: tags.bool, class: "cm-atom"},
  {tag: tags.url, class: "cm-link"},
  {tag: tags.labelName, class: "cm-variable-2"},
  {tag: tags.inserted, class: "cm-inserted"},
  {tag: tags.deleted, class: "cm-deleted"},
  {tag: tags.literal, class: "cm-atom"},
  {tag: tags.string, class: "cm-string"},
  {tag: tags.number, class: "cm-number"},
  {tag: [tags.regexp, tags.escape, tags.special(tags.string)], class: "cm-string-2"},
  {tag: tags.variableName, class: "cm-variable"},
  {tag: tags.local(tags.variableName), class: "cm-variable"},
  {tag: tags.definition(tags.variableName), class: "cm-def"},
  {tag: tags.special(tags.variableName), class: "cm-variable-2"},
  {tag: tags.definition(tags.propertyName), class: "cm-property"},
  {tag: tags.typeName, class: "cm-type"},
  {tag: tags.namespace, class: "cm-builtin"},
  {tag: tags.className, class: "cm-type"},
  {tag: tags.macroName, class: "cm-variable-2"},
  {tag: tags.propertyName, class: "cm-property"},
  {tag: tags.operator, class: "cm-operator"},
  {tag: tags.comment, class: "cm-comment"},
  {tag: tags.meta, class: "cm-meta"},
  {tag: tags.invalid, class: "cm-error"},
  {tag: tags.punctuation, class: "cm-punctuation"},
]);

export const languageNames = ["Plain Text", ...languages.map((language) => language.name)];

function positiveInteger(value) {
  return Number.isFinite(value) && value > 0 ? Math.floor(value) : null;
}

function normalizeOptions(raw = {}) {
  return {
    lineWrapping: raw.lineWrapping !== false,
    lineNumbers: raw.lineNumbers !== false,
    readOnly: raw.readOnly === true,
    autoCloseBrackets: raw.autoCloseBrackets !== false,
    matchBrackets: raw.matchBrackets === true,
    styleActiveLine: raw.styleActiveLine !== false,
    tabSize: positiveInteger(raw.tabSize) ?? 4,
    indentUnit: positiveInteger(raw.indentUnit) ?? 2,
  };
}

function findLanguage(lang) {
  const normalized = String(lang || "").trim().toLowerCase();
  if (!normalized) return null;
  return (
    LanguageDescription.matchLanguageName(languages, normalized, false)
    || LanguageDescription.matchFilename(languages, `x.${normalized}`)
    || LanguageDescription.matchLanguageName(languages, normalized, true)
  );
}

function booleanOptionsEqual(a, b) {
  return a.lineWrapping === b.lineWrapping
    && a.lineNumbers === b.lineNumbers
    && a.readOnly === b.readOnly
    && a.autoCloseBrackets === b.autoCloseBrackets
    && a.matchBrackets === b.matchBrackets
    && a.styleActiveLine === b.styleActiveLine
    && a.tabSize === b.tabSize
    && a.indentUnit === b.indentUnit;
}

export function createEditor(textarea, spec) {
  const initialOptions = normalizeOptions(spec.options);
  const compartments = {
    language: new Compartment(),
    lineWrapping: new Compartment(),
    lineNumbers: new Compartment(),
    readOnly: new Compartment(),
    closeBrackets: new Compartment(),
    matchBrackets: new Compartment(),
    activeLine: new Compartment(),
    tabSize: new Compartment(),
    indentUnit: new Compartment(),
  };

  let currentOptions = initialOptions;
  let currentLanguage = String(spec.lang || "");
  let languageSerial = 0;
  let suppressChange = false;
  let compositionActive = false;
  let compositionDirty = false;

  const api = {};
  const customKeymap = keymap.of([
    {
      key: "Escape",
      run(view) {
        if (spec.onEscape && !view.composing) {
          spec.onEscape(api);
          return true;
        }
        return false;
      },
    },
    {
      key: "Shift-Enter",
      run(view) {
        if (spec.onShiftEnter && !view.composing) {
          spec.onShiftEnter(api);
          return true;
        }
        return false;
      },
    },
  ]);

  function optionExtension(name) {
    switch (name) {
      case "lineWrapping":
        return currentOptions.lineWrapping ? EditorView.lineWrapping : [];
      case "lineNumbers":
        return currentOptions.lineNumbers ? lineNumbers() : [];
      case "readOnly":
        return [
          EditorState.readOnly.of(currentOptions.readOnly),
          EditorView.editable.of(!currentOptions.readOnly),
        ];
      case "closeBrackets":
        return currentOptions.autoCloseBrackets
          ? [closeBrackets(), keymap.of(closeBracketsKeymap)]
          : [];
      case "matchBrackets":
        return currentOptions.matchBrackets ? bracketMatching() : [];
      case "activeLine":
        return currentOptions.styleActiveLine
          ? [highlightActiveLine(), highlightActiveLineGutter()]
          : [];
      case "tabSize":
        return EditorState.tabSize.of(currentOptions.tabSize);
      case "indentUnit":
        return indentUnit.of(" ".repeat(currentOptions.indentUnit));
      default:
        return [];
    }
  }

  function applyLanguage(description, support) {
    const extension = support || (description && description.support) || [];
    view.dispatch({
      effects: compartments.language.reconfigure(extension),
    });
  }

  function loadLanguage(lang) {
    currentLanguage = String(lang || "");
    if (currentLanguage) {
      view.contentDOM.dataset.lang = currentLanguage;
      view.dom.dataset.lang = currentLanguage;
    } else {
      delete view.contentDOM.dataset.lang;
      delete view.dom.dataset.lang;
    }
    const serial = ++languageSerial;
    const description = findLanguage(currentLanguage);
    if (!description) {
      applyLanguage(null);
      return Promise.resolve(false);
    }
    if (description.support) {
      applyLanguage(description);
      return Promise.resolve(true);
    }
    return description.load().then((support) => {
      if (serial === languageSerial && view.dom.isConnected) {
        applyLanguage(description, support);
      }
      return true;
    }).catch((error) => {
      console.error("codemirror language load failed", currentLanguage, error);
      return false;
    });
  }

  const dark = document.documentElement.classList.contains("dark");
  const radix = (() => {
    try {
      const value = localStorage.getItem("radix-color");
      return value && value !== "null" && value !== "\"\"";
    } catch (_) {
      return false;
    }
  })();
  const themeClass = (radix ? "cm-s-lsradix" : "cm-s-solarized")
    + (dark ? " cm-s-dark" : " cm-s-light");

  const state = EditorState.create({
    doc: textarea.value || "",
    extensions: [
      EditorView.editorAttributes.of({class: `CodeMirror ${themeClass}`}),
      customKeymap,
      history(),
      drawSelection(),
      dropCursor(),
      highlightSpecialChars(),
      EditorState.allowMultipleSelections.of(true),
      EditorState.transactionExtender.of((transaction) => (
        transaction.isUserEvent("input.paste")
          ? {annotations: isolateHistory.of("after")}
          : null
      )),
      indentOnInput(),
      syntaxHighlighting(cmClassHighlighter),
      compartments.language.of([]),
      compartments.lineWrapping.of(optionExtension("lineWrapping")),
      compartments.lineNumbers.of(optionExtension("lineNumbers")),
      compartments.readOnly.of(optionExtension("readOnly")),
      compartments.closeBrackets.of(optionExtension("closeBrackets")),
      compartments.matchBrackets.of(optionExtension("matchBrackets")),
      compartments.activeLine.of(optionExtension("activeLine")),
      compartments.tabSize.of(optionExtension("tabSize")),
      compartments.indentUnit.of(optionExtension("indentUnit")),
      EditorView.contentAttributes.of({tabindex: "-1"}),
      EditorView.updateListener.of((update) => {
        if (!update.docChanged || suppressChange || !spec.onChange) return;
        if (compositionActive || view.composing) {
          compositionDirty = true;
        } else {
          spec.onChange(api);
        }
      }),
      EditorView.domEventHandlers({
        focus() {
          if (spec.onFocus) spec.onFocus(api);
        },
        blur() {
          if (spec.onBlur) spec.onBlur(api);
        },
      }),
      keymap.of([indentWithTab, ...defaultKeymap, ...historyKeymap]),
    ],
  });

  const host = textarea.parentNode;
  textarea.remove();
  const view = new EditorView({state, parent: host});
  if (spec.id) view.contentDOM.id = spec.id;
  if (spec.lang) {
    view.contentDOM.dataset.lang = spec.lang;
    view.dom.dataset.lang = spec.lang;
  }

  function noteCompositionStart() {
    if (compositionActive) return;
    compositionActive = true;
    if (spec.onCompositionStart) spec.onCompositionStart(api);
  }

  function noteCompositionEnd() {
    if (compositionActive && spec.onCompositionEnd) spec.onCompositionEnd(api);
    compositionActive = false;
    if (compositionDirty) {
      compositionDirty = false;
      if (!suppressChange && spec.onChange) spec.onChange(api);
    }
  }

  let calcResizeObserver = null;
  if (currentLanguage === "calc") {
    const codeEditor = view.dom.closest(".code-editor");
    const output = codeEditor && codeEditor.querySelector(".extensions__code-calc");
    const wrap = view.dom.closest(".ls-code-editor-wrap");
    if (output && wrap) {
      const syncCalcOutputWidth = () => {
        wrap.style.setProperty(
          "--calc-output-width",
          `${output.getBoundingClientRect().width}px`,
        );
        wrap.style.setProperty(
          "--calc-scrollbar-width",
          `${codeEditor.offsetWidth - codeEditor.clientWidth}px`,
        );
      };
      calcResizeObserver = new ResizeObserver(syncCalcOutputWidth);
      calcResizeObserver.observe(output);
      calcResizeObserver.observe(codeEditor);
      syncCalcOutputWidth();
    }
  }

  view.contentDOM.addEventListener("compositionstart", noteCompositionStart);
  view.contentDOM.addEventListener("compositionend", noteCompositionEnd);
  const editContext = view.contentDOM.editContext;
  if (editContext) {
    editContext.addEventListener("compositionstart", noteCompositionStart);
    editContext.addEventListener("compositionend", noteCompositionEnd);
  }

  function dispatchReplace(value) {
    suppressChange = true;
    try {
      view.dispatch({
        changes: {from: 0, to: view.state.doc.length, insert: value},
      });
    } finally {
      suppressChange = false;
    }
  }

  Object.assign(api, {
    view,
    getValue() {
      return view.state.doc.toString();
    },
    setValue(value) {
      dispatchReplace(String(value ?? ""));
    },
    destroy() {
      if (calcResizeObserver) calcResizeObserver.disconnect();
      view.destroy();
    },
    focus() {
      view.focus();
    },
    hasFocus() {
      return view.hasFocus;
    },
    contentElement() {
      return view.contentDOM;
    },
    wrapperElement() {
      return view.dom;
    },
    getInputField() {
      return view.contentDOM;
    },
    getWrapperElement() {
      return view.dom;
    },
    setLanguage(lang) {
      return loadLanguage(lang);
    },
    setReadOnly(flag) {
      api.applyOptions({...currentOptions, readOnly: flag === true});
    },
    applyOptions(rawOptions) {
      const next = normalizeOptions(rawOptions);
      if (booleanOptionsEqual(next, currentOptions)) return;
      currentOptions = next;
      view.dispatch({
        effects: [
          compartments.lineWrapping.reconfigure(optionExtension("lineWrapping")),
          compartments.lineNumbers.reconfigure(optionExtension("lineNumbers")),
          compartments.readOnly.reconfigure(optionExtension("readOnly")),
          compartments.closeBrackets.reconfigure(optionExtension("closeBrackets")),
          compartments.matchBrackets.reconfigure(optionExtension("matchBrackets")),
          compartments.activeLine.reconfigure(optionExtension("activeLine")),
          compartments.tabSize.reconfigure(optionExtension("tabSize")),
          compartments.indentUnit.reconfigure(optionExtension("indentUnit")),
        ],
      });
    },
    currentOptions() {
      return {...currentOptions};
    },
    setCursorOffset(offset) {
      const pos = Math.max(0, Math.min(view.state.doc.length, Number(offset) || 0));
      view.dispatch({selection: {anchor: pos}, scrollIntoView: true});
    },
    selectionStart() {
      return view.state.selection.main.from;
    },
    selectionEnd() {
      return view.state.selection.main.to;
    },
    docLength() {
      return view.state.doc.length;
    },
    isComposing() {
      return view.composing;
    },
    refresh() {
      view.requestMeasure();
    },
    save() {
      // Kept for CM5 compatibility probes; CM6 does not write back to a textarea.
    },
  });

  // Compatibility with existing probes and user scripts that use the CM5
  // element contract. The methods delegate to the same CM6 view.
  view.dom.CodeMirror = {
    getValue: api.getValue,
    setValue: api.setValue,
    focus: api.focus,
    hasFocus: api.hasFocus,
    refresh: api.refresh,
    save: api.save,
    getInputField: () => view.contentDOM,
    getWrapperElement: () => view.dom,
    setOption(name, value) {
      if (name === "readOnly") api.setReadOnly(value === true || value === "nocursor");
    },
    getOption(name) {
      return api.currentOptions()[name];
    },
  };

  loadLanguage(currentLanguage);
  return api;
}
