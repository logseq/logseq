(ns logseq.common.util.highlight
  "Built-in inline colored-highlight tokens such as [[#blue]]==text==."
  (:require [clojure.string :as string]))

(def colors
  "Highlight and block-background color names, matching --ls-highlight-color-*."
  ["yellow" "red" "pink" "green" "blue" "purple" "gray"])

(def ^:private color-set (set colors))

(defn- token-name
  [s]
  (when (string? s)
    (cond
      (and (string/starts-with? s "[[#")
           (string/ends-with? s "]]"))
      (subs s 3 (- (count s) 2))

      (string/starts-with? s "#")
      (subs s 1)

      (string/starts-with? s "HashTag-")
      (subs s 8)

      :else
      nil)))

(defn color-name
  "Return the built-in highlight color for a page-ref token such as \"#blue\",
  \"[[#blue]]\", or the stored \"HashTag-blue\" title. Nil for anything else,
  including user page names that merely contain a hash."
  [s]
  (let [n (some-> (token-name s) string/lower-case)]
    (when (contains? color-set n)
      n)))

(defn page-ref-color
  "Color name when `item` is a mldoc Page_ref highlight token, otherwise nil."
  [item]
  (when (and (vector? item) (= "Link" (first item)))
    (let [url (:url (second item))]
      (when (= "Page_ref" (first url))
        (color-name (second url))))))

(defn highlight-inlines
  "Inner inlines of a mldoc Highlight emphasis, otherwise nil."
  [item]
  (when (and (vector? item) (= "Emphasis" (first item)))
    (let [[[kind] data] (second item)]
      (when (= "Highlight" kind)
        data))))

(defn split-colored-highlight
  "If `items` starts with a highlight color page-ref, optionally followed by a
  highlight emphasis, return {:color :content :remaining}. `content` is nil when
  the token is not followed by ==text==."
  [items]
  (when-let [color (page-ref-color (first items))]
    (if-let [content (highlight-inlines (second items))]
      {:color color :content content :remaining (nnext items)}
      {:color color :content nil :remaining (next items)})))
