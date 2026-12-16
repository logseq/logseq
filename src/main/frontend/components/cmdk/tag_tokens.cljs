(ns frontend.components.cmdk.tag-tokens
  "Pure helpers for `#tag` tokens typed into the Omnibox input: finding the
   tokens and their positions, the title left once they are taken out, ranking
   tags for a token and spotting a likely typo. No DB or DOM access."
  (:require [clojure.string :as string]))

(defn- whitespace?
  [ch]
  (and (some? ch) (some? (re-find #"\s" ch))))

(def ^:private tag-delimiters
  "Characters that end a plain `#name`, as the editor's parser reads tags."
  #{"," "!" "?" ":" "\"" "'"})

(def ^:private tag-trailing
  "Characters a plain `#name` may contain but not end with (`#v1.2`, but
   `#Lecture.` is Lecture)."
  #{"." ";"})

(defn- word-end
  "Index where a plain `#name` token that starts at `from` ends: the first
   whitespace or delimiter, less any trailing `.`/`;`, or the end of `s`."
  [s from]
  (let [n (count s)
        end (loop [i from]
              (if (and (< i n)
                       (let [ch (nth s i)]
                         (not (or (whitespace? ch) (contains? tag-delimiters ch)))))
                (recur (inc i))
                i))]
    (loop [end end]
      (if (and (> end from) (contains? tag-trailing (nth s (dec end))))
        (recur (dec end))
        end))))

(defn- token-at
  "The token a `#` at index `i` starts, or nil when this `#` doesn't start a
   tag: it must open the input or follow whitespace, so `C#` and `a.com/#b`
   stay text."
  [s i]
  (let [n (count s)]
    (when (or (zero? i) (whitespace? (nth s (dec i))))
      (if (string/starts-with? (subs s (inc i)) "[[")
        (let [name-start (+ i 3)
              close (string/index-of s "]]" name-start)]
          (if close
            {:start i :end (+ close 2) :name (subs s name-start close)
             :bracket? true :closed? true}
            {:start i :end n :name (subs s name-start)
             :bracket? true :closed? false}))
        (let [end (word-end s (inc i))
              name (subs s (inc i) end)]
          (cond
            ;; `##`, `#a#b`: not a tag Logseq can name
            (string/includes? name "#") nil
            ;; a lone `#` only counts while it's the last thing typed, so
            ;; "just typed #" can open the picker; "a # b" stays text
            (and (string/blank? name) (< end n)) nil
            :else {:start i :end end :name name :bracket? false :closed? true}))))))

(defn parse
  "All `#tag` tokens in `s`, in order: maps of
   {:start :end :name :bracket? :closed?}, `:end` exclusive. A token's
   `:name` is blank for a lone trailing `#`."
  [s]
  (let [s (or s "")
        n (count s)]
    (loop [i 0 tokens []]
      (if-let [hash-idx (when (< i n) (string/index-of s "#" i))]
        (if-let [token (token-at s hash-idx)]
          (if (and (:bracket? token) (string/includes? (:name token) "#"))
            ;; `#[[x #y]]`: no tag can be named with a #, and the # inside
            ;; doesn't start one either
            (recur (:end token) tokens)
            (recur (:end token) (conj tokens token)))
          (recur (inc hash-idx) tokens))
        tokens))))

(defn tag-token?
  "Whether a token names a tag (a lone `#` doesn't)."
  [token]
  (not (string/blank? (:name token))))

(defn tag-names
  "Tag names in `s`, trimmed, in typed order, without duplicates (ignoring
   case, as tags are looked up: the first spelling wins)."
  [s]
  (->> (parse s)
       (filter tag-token?)
       (map (comp string/trim :name))
       (remove string/blank?)
       (reduce (fn [[seen acc] tag-name]
                 (let [k (string/lower-case tag-name)]
                   (if (contains? seen k) [seen acc] [(conj seen k) (conj acc tag-name)])))
               [#{} []])
       second))

(defn- remove-tokens
  "`s` without `tokens`, whitespace collapsed. Separators left between tags
   (`#a, #b`) go with them, and punctuation right after a tag closes up to
   the text before it (`Notes #Lecture.` → `Notes.`)."
  [s tokens]
  (let [segments (loop [pos 0 [token & more] tokens acc []]
                   (if token
                     (recur (:end token) more (conj acc (subs s pos (:start token))))
                     (conj acc (subs s pos))))]
    (-> (reduce (fn [acc [i segment]]
                  (let [after-token? (pos? i)
                        segment (if (and after-token? (re-matches #"[\s,;:]*" segment))
                                  " "
                                  segment)]
                    (if (and after-token? (re-find #"^[.,;:!?]" segment))
                      (str (string/trimr acc) segment)
                      (str acc segment))))
                ""
                (map-indexed vector segments))
        (string/replace #"\s+" " ")
        string/trim
        (string/replace #"^[,;:]\s*|\s*[,;:]$" ""))))

(defn strip-tags
  "`s` without its tag tokens: the title of the page the tags go on. A lone
   `#` just typed goes too (creating a page drops it as well)."
  [s]
  (let [s (or s "")]
    (remove-tokens s (parse s))))

(defn search-text
  "What the Omnibox searches for: `s` without its `#` tokens (a lone `#`
   too), since `#` only tags the page being created and never filters. Falls
   back to `s` when nothing else is left, so a bare `#Lecture` still finds
   the tag."
  [s]
  (let [s (or s "")
        tokens (parse s)]
    (if (empty? tokens)
      s
      (let [text (remove-tokens s tokens)]
        (if (string/blank? text) s text)))))

(defn token-at-caret
  "The token the caret is in or right at the end of. `caret` is a string
   index; a caret just before the `#` is outside the token."
  [tokens caret]
  (some (fn [{:keys [start end] :as token}]
          (when (and (< start caret) (<= caret end)) token))
        tokens))

(defn ->text
  "How a tag name is written in the input: `#Name`, or `#[[Name]]` when the
   name has whitespace or a comma."
  [tag-name]
  (if (re-find #"[\s,]" tag-name)
    (str "#[[" tag-name "]]")
    (str "#" tag-name)))

(defn replace-token
  "Replace `token` in `s` with `tag-name`; returns [new-s caret-after]."
  [s token tag-name]
  (let [text (->text tag-name)
        before (subs s 0 (:start token))
        after (subs s (:end token))]
    [(str before text after) (+ (count before) (count text))]))

;; Ranking --------------------------------------------------------------------

(defn- normalize
  [s]
  (string/replace (string/lower-case s) #"[\s\-_]+" ""))

(defn index-tags
  "`tags` with their titles lower-cased and normalized once, so ranking and
   typo checks don't redo it for every tag on every keystroke."
  [tags]
  (mapv (fn [tag]
          (assoc tag
                 ::title-lc (string/lower-case (:block/title tag))
                 ::title-norm (normalize (:block/title tag))))
        tags))

(defn- title-lc [tag] (or (::title-lc tag) (string/lower-case (:block/title tag))))

(defn- title-norm [tag] (or (::title-norm tag) (normalize (:block/title tag))))

(defn- match-tier
  [q-lc t-lc]
  (cond
    (= q-lc t-lc) 0
    (string/starts-with? t-lc q-lc) 1
    (string/includes? t-lc q-lc) 2
    :else nil))

(defn rank
  "Tags for the token text `q`: exact match, then prefix, then contains. In a
   tier, shorter titles come first (Lecture before Lectures before
   lecture-notes), then tags used on more pages. `tags` are maps with
   `:block/title` and an optional `:page-count`. A blank `q` lists every tag,
   most used first."
  [q tags]
  (let [q-lc (string/lower-case (string/trim (or q "")))
        sort-key (fn [tier tag]
                   [tier (count (:block/title tag)) (- (or (:page-count tag) 0))
                    (title-lc tag)])]
    (if (string/blank? q-lc)
      (sort-by (fn [tag] [(- (or (:page-count tag) 0)) (title-lc tag)]) tags)
      (->> tags
           (keep (fn [tag]
                   (when-let [tier (match-tier q-lc (title-lc tag))]
                     [(sort-key tier tag) (assoc tag :match tier)])))
           (sort-by first)
           (map second)))))

(defn ghost-suffix
  "What the ghost completion adds after the typed `q` when the top match
   starts with it, e.g. \"ture\" for `lec` → Lecture. Nil when there's nothing
   to add."
  [q top]
  (let [title (:block/title top)
        q (or q "")]
    (when (and title
               (not (string/blank? q))
               (> (count title) (count q))
               (string/starts-with? (string/lower-case title) (string/lower-case q)))
      (subs title (count q)))))

;; Did you mean ---------------------------------------------------------------

(defn- osa-distance
  "Edit distance counting a swap of two neighbouring characters as one edit."
  [a b]
  (let [la (count a) lb (count b)
        d (make-array (inc la))]
    (dotimes [i (inc la)]
      (aset d i (make-array (inc lb)))
      (aset (aget d i) 0 i))
    (dotimes [j (inc lb)]
      (aset (aget d 0) j j))
    (dotimes [i' la]
      (dotimes [j' lb]
        (let [i (inc i') j (inc j')
              cost (if (= (.charAt a i') (.charAt b j')) 0 1)
              v (min (inc (aget (aget d (dec i)) j))
                     (inc (aget (aget d i) (dec j)))
                     (+ (aget (aget d (dec i)) (dec j)) cost))
              v (if (and (> i 1) (> j 1)
                         (= (.charAt a i') (.charAt b (- j 2)))
                         (= (.charAt a (- i 2)) (.charAt b j')))
                  (min v (+ (aget (aget d (- i 2)) (- j 2)) cost))
                  v)]
          (aset (aget d i) j v))))
    (aget (aget d la) lb)))

(defn did-you-mean
  "A tag that `q` is likely a typo of, or nil. Only when no tag matches `q`
   exactly or by prefix — then the picker or the ghost already offer it."
  [q tags]
  (let [q' (normalize (string/trim (or q "")))
        max-distance (if (<= (count q') 4) 1 2)]
    (when (and (>= (count q') 3)
               (let [q-lc (string/lower-case (string/trim q))]
                 (not-any? #(string/starts-with? (title-lc %) q-lc) tags)))
      (->> tags
           (keep (fn [tag]
                   (let [title' (title-norm tag)]
                     (when (<= (js/Math.abs (- (count title') (count q'))) max-distance)
                       (let [distance (osa-distance q' title')]
                         (when (<= distance max-distance)
                           [[distance (- (or (:page-count tag) 0))] tag]))))))
           (sort-by first)
           first
           second))))
