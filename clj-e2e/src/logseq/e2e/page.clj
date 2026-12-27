(ns logseq.e2e.page
  (:require [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.locator :as loc]
            [logseq.e2e.util :as util]
            [wally.main :as w])
  (:import (com.microsoft.playwright Locator$GetByRoleOptions Locator$GetByTextOptions Page$GetByRoleOptions
                                     TimeoutError)
           (com.microsoft.playwright.options AriaRole)
           (org.opentest4j AssertionFailedError)))

(def ^:private page-in-search-index-js
  "Page function, with a page title: whether the app's search returns that
  page, with the built-in nodes Cmd K's search includes. The page and the
  search answer later, so each check reads the answers to the one before it
  and, when none is pending, asks again. Should either fail, the next check
  throws its error."
  "(title) => {
     const all = window.__e2eInSearchIndex || (window.__e2eInSearchIndex = {});
     const s = all[title] || (all[title] = {});
     if (s.error) { delete all[title]; throw new Error(s.error); }
     if (s.found) { delete all[title]; return true; }
     if (!s.pending) {
       s.pending = true;
       const api = window.logseq.api;
       Promise.all([api.get_page(title), api.search(title, {'built-in?': true})])
         .then(([page, r]) => { s.found = !!page && ((r && r.blocks) || []).some((b) => b.uuid === page.uuid); },
               (e) => { s.error = String(e); })
         .then(() => { s.pending = false; });
     }
     return false;
   }")

(defn wait-for-page-in-search-index!
  "Waits until the app's search index returns page `page-name`, which
  `goto-page` needs: Cmd K searches the index once for what was typed and
  doesn't search again when the index changes. A new graph indexes the pages
  it comes with (Library, Contents, ...) only in a full build the app defers
  until a second after the graph loads and the editor is idle, so a search
  typed sooner shows no row for them. Pages a test creates are indexed as
  they are created. Throws at the bound, saying what it waited for."
  [page-name]
  (util/wait-for-page-fn! (format "the search index returns page %s" (pr-str page-name))
                          page-in-search-index-js page-name))

(def ^:private goto-page-attempts
  "`goto-page`'s attempts: its search, and one more after Esc."
  2)

(defn- page-not-found-yet
  "Runs `util/search-and-click` for `page-name`: nil when it clicked the
  page's row, else the error that says the row isn't there yet. That is the
  visibility assertion's failure (`AssertionFailedError`), as
  `repeat-until-visible` gives up with, or a Playwright `TimeoutError`; any
  other error is a real failure, and it propagates."
  [page-name]
  (try
    (util/search-and-click page-name)
    nil
    (catch AssertionFailedError e e)
    (catch TimeoutError e e)))

(defn goto-page
  "Opens page `page-name` from search. An attempt that doesn't find its row
  yet prints an `E2E-RETRY` line, and after Esc the next one searches again:
  at most `goto-page-attempts`. When none finds it, this throws the last
  attempt's error, as it is."
  [page-name]
  (assert (string? page-name) page-name)
  (loop [attempt 1]
    (when-let [e (page-not-found-yet page-name)]
      (let [last? (= attempt goto-page-attempts)]
        (util/print-retry! "goto-page" attempt goto-page-attempts page-name e
                           (if last? "giving up" "retrying"))
        (when last?
          (throw e))
        (k/esc)
        (recur (inc attempt))))))

(defn get-page-name
  []
  (util/get-text "div[data-testid='page title'] .block-title-wrap"))

(def ^:private create-page-dialog
  "Choosing \"New page\" in search morphs the search dialog in place into an
  inline dialog showing the new page."
  "div[role='dialog'].ls-dialog-cmdk")

(defn- page-title
  "Locator for the page title reading exactly `title` within `container-q`."
  [container-q title]
  (.getByText (w/-query (str container-q " div[data-testid='page title']"))
              title
              (.setExact (Locator$GetByTextOptions.) true)))

(defn- click-create-page-item
  [title]
  (util/search title)
  ;; the create row, named as it reads with the new name unquoted
  (let [create-page-item (.getByRole (w/get-page) AriaRole/OPTION
                                     (-> (Page$GetByRoleOptions.)
                                         (.setName (str "New page: " title))
                                         (.setExact true)))]
    (w/wait-for create-page-item)
    (w/click (.first create-page-item))))

(defn- open-page-from-create-dialog
  [title]
  (let [dialog (w/-query create-page-dialog)]
    (w/wait-for (page-title create-page-dialog title))
    (w/click (.getByRole dialog AriaRole/BUTTON
                         (-> (Locator$GetByRoleOptions.)
                             (.setName "Open page")
                             (.setExact true))))
    (w/wait-for-not-visible create-page-dialog)))

(defn- edit-new-page
  "Start editing the page's first block, as creating a page from search used to."
  [title]
  (w/wait-for (page-title "#main-content-container" title))
  (w/click "#main-content-container .ls-page-blocks .block-add-button")
  (util/wait-editor-visible))

(defn new-page
  "Create page `title` from search, open it and start editing its first block."
  [title]
  (try
    (click-create-page-item title)
    (catch TimeoutError _e
      (k/esc)
      (click-create-page-item title)))
  (open-page-from-create-dialog title)
  (edit-new-page title))

(defn delete-page
  [page-name]
  (goto-page page-name)
  (w/click ".toolbar-dots-btn")
  (w/click "[role='menuitem'] div:text('Delete page')")
  (w/click "div[role='alertdialog'] button:text('Confirm')"))

(defn rename-page
  [old-page-name new-page-name]
  (goto-page old-page-name)
  (w/click "div[data-testid='page title']")
  (b/save-block new-page-name)
  (k/esc))

(defn- set-tag-extends
  [extends & [retry-count]]
  (let [retry-count (or retry-count 5)]
    (util/wait-timeout 500)
    (w/click (loc/filter ".property-value" :has-text "root tag"))
    (let [extends-visible? (mapv #(w/visible? (format "div:has(> button):has(div:text('%s'))" %)) extends)]
      (if (every? identity extends-visible?)
        (doseq [extend extends]
          (w/click (format "div:has(> button):has(div:text('%s'))" extend)))
        (if (zero? retry-count)
          (throw (ex-info "parent-tag not found" {:extends extends :visible? extends-visible?}))
          (do (k/esc)
              (set-tag-extends extends (dec retry-count))))))))

(defn convert-to-tag
  [page-name & {:keys [extends]}]
  (goto-page page-name)
  (util/right-click "div[data-testid='page title']")
  (w/click (loc/filter "div[role='menuitem']" :has-text "convert to tag"))
  (assert/assert-is-visible ".ls-page-icon")
  (when (seq extends)
    (set-tag-extends extends)
    (k/esc)))
