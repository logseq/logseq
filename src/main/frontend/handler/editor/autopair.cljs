(ns ^:no-doc frontend.handler.editor.autopair
  (:require [clojure.string :as string]
            [frontend.commands :as commands]
            [frontend.context.i18n :refer [t]]
            [frontend.handler.notification :as notification]
            [frontend.state :as state]
            [frontend.util :as util]
            [frontend.util.cursor :as cursor]
            [frontend.util.text :as text-util]
            [goog.dom :as gdom]
            [goog.object :as gobj]
            [logseq.common.util.block-ref :as block-ref]
            [logseq.common.util.page-ref :as page-ref]))

;; Editor should track some useful information, like editor modes.
;; For example:
;; 1. Which file format is it, markdown or org mode?
;; 2. Is it in the properties area? Then we can enable the ":" autopair
(def autopair-map
  {"[" "]"
   "{" "}"
   "(" ")"
   "`" "`"
   "~" "~"
   "*" "*"
   "_" "_"
   "$" "$"
   "^" "^"
   "=" "="
   "/" "/"
   "+" "+"})
;; ":" ":"                              ; TODO: only properties editing and org mode tag

(def reversed-autopair-map
  (zipmap (vals autopair-map)
          (keys autopair-map)))

(def autopair-when-selected
  #{"*" "^" "_" "=" "+" "/"})

(def delete-map
  (assoc autopair-map
         ":" ":"))

(defn last-backtick-runs
  [value]
  (let [pattern (js/RegExp. "`+" "g")]
    (loop [positions {}]
      (if-let [match (.exec pattern value)]
        (recur (assoc positions (count (aget match 0)) (.-index match)))
        positions))))

(defn inside-inline-code?
  "Check whether `pos` is inside inline code on the current line.
  Resolve matching backtick runs first; a trailing unmatched run is treated
  as unfinished code for editing. Backslash escapes apply only outside code."
  [value pos]
  (when (and (string? value) (number? pos) (<= 0 pos (count value)))
    (let [prefix (subs value 0 pos)
          line-start (inc (or (string/last-index-of prefix "\n") -1))]
      (if-not (string/includes? (subs prefix line-start) "`")
        false
        (let [line-end (or (string/index-of value "\n" pos) (count value))
              line (subs value line-start line-end)
              caret (- pos line-start)
              outside-code (js/RegExp. #"\\[\s\S]|`+" "g")
              inside-code (js/RegExp. "`+" "g")
              last-backticks (delay (last-backtick-runs line))]
          (loop [from 0 code-width nil unfinished? false]
            (let [pattern (if code-width inside-code outside-code)]
              (set! (.-lastIndex pattern) from)
              (if-let [match (.exec pattern line)]
                (let [token (aget match 0)
                      start (.-index match)
                      end (.-lastIndex pattern)
                      width (count token)]
                  (cond
                    code-width
                    (if (= width code-width)
                      (if (< caret end) true (recur end nil false))
                      (recur end code-width false))

                    (not= "`" (.charAt token 0))
                    (recur end nil unfinished?)

                    (< start (get @last-backticks width start))
                    ;; Even after the caret, a closing run takes precedence
                    ;; over a shorter backtick pair inside the span.
                    (if (<= caret start) false (recur end width false))

                    (< start caret end)
                    ;; Keep the empty autopair (`|`) an editing context.
                    true

                    :else (recur end nil (or unfinished? (< start caret)))))
                unfinished?))))))))

(defn autopair
  [input-id prefix _format _option]
  (let [suffix (get autopair-map prefix)
        selected (util/get-selected-text)
        postfix (str selected suffix)
        value (str prefix postfix)
        input (gdom/getElement input-id)]
    (when value
      (let [[prefix _pos] (commands/simple-replace! input-id value selected
                                                    {:backward-pos (count postfix)
                                                     :check-fn (fn [new-value prefix-pos]
                                                                 (when (>= prefix-pos 0)
                                                                   [(subs new-value prefix-pos (+ prefix-pos 2))
                                                                    (+ prefix-pos 2)]))})]
        (cond
          (and (= prefix page-ref/left-brackets)
               (not (inside-inline-code? (.-value input) (cursor/pos input))))
          (do
            (commands/handle-step [:editor/search-page])
            (state/set-editor-action-data! {:pos (cursor/get-caret-pos input)
                                            :selected selected}))

          (= prefix block-ref/left-parens)
          (notification/show!
           (t :editor/reference-node-use-page-ref)
           :warning)

          (= prefix block-ref/left-parens)
          (do
            (commands/handle-step [:editor/search-block :reference])
            (state/set-editor-action-data! {:pos (cursor/get-caret-pos input)
                                            :selected selected})))))))

(defn surround-by?
  [input before end]
  (when input
    (let [value (gobj/get input "value")
          pos (cursor/pos input)]
      (text-util/surround-by? value pos before end))))

(defn autopair-left-paren?
  [input key]
  (and (= key "(")
       (or (surround-by? input :start "")
           (surround-by? input "\n" "")
           (surround-by? input " " "")
           (surround-by? input "]" "")
           (surround-by? input "(" ""))))

(defn wrapped-by?
  [input before end]
  (when input
    (let [value (gobj/get input "value")
          pos (cursor/pos input)]
      (when (>= pos 0)
        (text-util/wrapped-by? value pos before end)))))
