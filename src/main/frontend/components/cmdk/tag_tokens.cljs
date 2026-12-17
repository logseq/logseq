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
              ;; `#[[Books [to read]]]` closes at the last `]]` of the run
              close (when-let [close (string/index-of s "]]" name-start)]
                      (loop [close close]
                        (if (= "]" (get s (+ close 2))) (recur (inc close)) close)))]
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
       (reduce (fn [[seen acc] tag-name]
                 (let [k (string/lower-case tag-name)]
                   (if (contains? seen k) [seen acc] [(conj seen k) (conj acc tag-name)])))
               [#{} []])
       second))

(defn sole-tag
  "The tag name when `s` is nothing but one tag (`#Lecture`,
   `#[[Fall 2026]]`), or nil."
  [s]
  (let [s (or s "")
        ;; a lone `#` just typed after it doesn't count (`#Lecture #`)
        [token & more] (filter tag-token? (parse s))]
    (when (and token
               (empty? more)
               (string/blank? (subs s 0 (:start token)))
               (string/blank? (string/replace (subs s (:end token)) #"#$" "")))
      (string/trim (:name token)))))

(defn class-text
  "The text a leading `#` names as a tag when it is no tag token itself
   (`# Research`, `##Research`): what follows the `#`s, or what follows an
   empty tag (`#[[]] Notes`), which names nothing itself."
  [s]
  (let [s (or s "")
        lead (first (parse s))]
    (if (and lead (zero? (:start lead)) (not (tag-token? lead)))
      (subs s (:end lead))
      (string/replace s #"^#+" ""))))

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
   back to `s` when nothing else is left but a tag, so a bare `#Lecture`
   still finds the tag. A lone `#` names none and searches nothing: the
   results stay those of the empty input."
  [s]
  (let [s (or s "")
        tokens (parse s)]
    (if (empty? tokens)
      s
      (let [text (remove-tokens s tokens)]
        (if (and (string/blank? text) (some tag-token? tokens)) s text)))))

(defn token-at-caret
  "The token the caret is in or right at the end of. `caret` is a string
   index; a caret just before the `#` is outside the token. Given the text
   `s`, a caret past `.`s or `;`s right after a plain tag is in it too (a
   tag can hold them but not end with them: `#Node.` on the way to
   `#Node.js`), and the token's `:reach` is the caret."
  ([tokens caret] (token-at-caret tokens caret nil))
  ([tokens caret s]
   (some (fn [{:keys [start end bracket?] :as token}]
           (cond
             (and (< start caret) (<= caret end))
             token

             (and s (not bracket?) (< end caret (inc (count s)))
                  (re-matches #"[.;]+" (subs s end caret)))
             (assoc token :reach caret)))
         tokens)))

(defn bracket-edit
  "How an edit at `caret` (collapsed) in `s` changes a `#[[` tag, or nil for
   a plain one. `input-type` and `data` are the `beforeinput` event's.
   - the `[` that makes `#[[` closes it too, the caret between the brackets
     (`#[[|]]`), unless text follows right after the caret
   - `]` typed in front of a tag's closing `]` steps over it
   - ⌫ in an empty `#[[|]]` takes back the `[` that closed it (`#[|`)
   {:replace [from to text] :caret n}, `:replace` nil when only the caret
   moves."
  [s caret input-type data]
  (let [s (or s "")
        n (count s)
        token (token-at-caret (parse s) caret)]
    (case input-type
      "insertText"
      (cond
        (and (= data "[")
             (>= caret 2)
             (= "#[" (subs s (- caret 2) caret))
             (or (= caret 2) (whitespace? (nth s (- caret 3))))
             (or (= caret n) (whitespace? (nth s caret))))
        {:replace [caret caret "[]]"] :caret (inc caret)}

        (and (= data "]")
             (:bracket? token) (:closed? token)
             (<= (- (:end token) 2) caret (dec (:end token))))
        {:replace nil :caret (inc caret)})

      "deleteContentBackward"
      (when (and (:bracket? token) (:closed? token)
                 (= (:end token) (+ (:start token) 5))
                 (= caret (+ (:start token) 3)))
        {:replace [(- caret 1) (+ caret 2) ""] :caret (- caret 1)})

      nil)))

(defn- reads-back?
  "Whether `text` reads back as just the tag `tag-name`."
  [text tag-name]
  (let [[token & more] (parse text)]
    (and token
         (empty? more)
         (zero? (:start token))
         (= (:end token) (count text))
         (= tag-name (:name token)))))

(defn ->text
  "How a tag name is written in the input: `#Name`, or `#[[Name]]` when the
   plain form would read back as another tag (a space, a comma, an
   apostrophe, a trailing `.` …). Nil when neither form reads back (a name
   with `]]` inside), so the tag can't be typed."
  [tag-name]
  (let [plain (str "#" tag-name)
        bracket (str "#[[" tag-name "]]")]
    (cond
      (reads-back? plain tag-name) plain
      (reads-back? bracket tag-name) bracket)))

(defn tag-text
  "A tag as rows and buttons name it: `#Name`, spaces and all."
  [tag-name]
  (str "#" tag-name))

(defn replace-token
  "Replace `token` in `s` with the tag `tag-name`. With `:space? true` the
   caret goes past one space after the tag (added unless one is already
   there, or punctuation that ends the tag follows), so typing goes on
   outside it, as after picking a tag in the editor. A plain `#Name` that
   would run into the text after it is written `#[[Name]]`. Returns
   [new-s caret-after]."
  [s token tag-name & {:keys [space?]}]
  (let [before (subs s 0 (:start token))
        after (subs s (:end token))
        text (let [text (or (->text tag-name) (str "#[[" tag-name "]]"))
                   [token] (parse (str text (re-find #"^\S*" after)))]
               (if (and (= (:end token) (count text)) (= tag-name (:name token)))
                 text
                 (str "#[[" tag-name "]]")))
        space-after? (some? (re-find #"^\s" after))
        ;; `#lec, more` → `#Lecture, more`
        ends-tag? (some? (re-find #"^[,!?:\"'.;]" after))
        text (if (and space? (not space-after?) (not ends-tag?)) (str text " ") text)]
    [(str before text after)
     (cond-> (+ (count before) (count text))
       (and space? space-after?) inc)]))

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

(defn- match-tier
  [q-lc t-lc]
  (cond
    (= q-lc t-lc) 0
    (string/starts-with? t-lc q-lc) 1
    (string/includes? t-lc q-lc) 2
    :else nil))

(defn rank
  "Tags (from `index-tags`) for the token text `q`: exact match, then
   prefix, then contains, each with `:match` 0/1/2. In a tier, shorter
   titles come first (Lecture before Lectures before lecture-notes), then
   tags used on more pages (`:page-count`)."
  [q tags]
  (let [q-lc (string/lower-case (string/trim (or q "")))]
    (when-not (string/blank? q-lc)
      (->> tags
           (keep (fn [tag]
                   (when-let [tier (match-tier q-lc (::title-lc tag))]
                     [[tier (count (:block/title tag)) (- (or (:page-count tag) 0)) (::title-lc tag)]
                      (assoc tag :match tier)])))
           (sort-by first)
           (map second)))))

(defn ghost-suffix
  "What ⇥ would add after `typed` (the token's text after its `#`, e.g.
   `lec`) to write the tag `title` (`Lecture` → \"ture\"). Nil unless what
   ⇥ writes starts with what was typed: `#fall` doesn't complete to
   `#[[Fall 2026]]`, but `#[[fall` does."
  [typed title]
  (let [typed (or typed "")
        written (some-> (->text title) (subs 1))]
    (when (and written
               (not (string/blank? typed))
               (> (count written) (count typed))
               (string/starts-with? (string/lower-case written) (string/lower-case typed)))
      (subs written (count typed)))))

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
                 (not-any? #(string/starts-with? (::title-lc %) q-lc) tags)))
      (->> tags
           (keep (fn [tag]
                   (let [title' (::title-norm tag)]
                     (when (<= (js/Math.abs (- (count title') (count q'))) max-distance)
                       (let [distance (osa-distance q' title')]
                         (when (<= distance max-distance)
                           [[distance (- (or (:page-count tag) 0))] tag]))))))
           (sort-by first)
           first
           second))))
