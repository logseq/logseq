(ns logseq.e2e.graph
  (:require [logseq.e2e.assert :as assert]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.locator :as loc]
            [logseq.e2e.playwright-page :as pw-page]
            [logseq.e2e.util :as util]
            [wally.main :as w]))

(defn- refresh-all-remote-graphs
  []
  (w/click "span:text(\"Refresh\")"))

(defn goto-all-graphs
  []
  (util/search-and-click "Go to all graphs"))

(def ^:private e2ee-password-modal ".e2ee-password-modal-content")
(def ^:private e2ee-new-password-input (str e2ee-password-modal " input[placeholder=\"Enter password\"]"))
(def ^:private e2ee-new-password-confirm-input (str e2ee-password-modal " input[placeholder=\"Enter password again\"]"))
(def ^:private e2ee-password-input (str e2ee-password-modal " .ls-toggle-password-input input"))
(def ^:private e2ee-password-submit (str e2ee-password-modal " button:text(\"Submit\")"))
(def ^:private cloud-ready-indicator "button.cloud.on.idle")
(def ^:private new-graph-dialog ".new-graph")
(def ^:private new-graph-submit (str new-graph-dialog " button:not([disabled]):text(\"Submit\")"))
(def ^:private rtc-sync-toggle "button#rtc-sync")
(def ^:private rtc-graph-e2ee-toggle "button#rtc-graph-e2ee")
(def ^:private e2ee-password-poll-ms 250)
(def ^:private e2ee-password-prompt-grace-ms 2000)

(defn- input-e2ee-password
  []
  (if (w/visible? e2ee-new-password-confirm-input)
    (do
      (w/click e2ee-new-password-input)
      (util/input "e2etest")
      (w/click e2ee-new-password-confirm-input)
      (util/input "e2etest"))
    (do
      (w/click (.first (w/-query e2ee-password-input)))
      (util/input "e2etest")))
  (w/click e2ee-password-submit)
  (w/wait-for-not-visible e2ee-password-modal))

(defn- maybe-input-e2ee-password
  []
  ;; Password input prompt is optional for accounts with already initialized keys/password.
  ;; Cloud-ready can still be visible from the previous graph right after submit,
  ;; so wait for it to stay visible briefly before treating it as the terminal state.
  (loop [remaining-ms 20000
         cloud-ready-ms 0]
    (cond
      (w/visible? e2ee-password-modal)
      (input-e2ee-password)

      (and (>= cloud-ready-ms e2ee-password-prompt-grace-ms)
           (w/visible? cloud-ready-indicator))
      nil

      (<= remaining-ms 0)
      nil

      :else
      (let [cloud-ready? (w/visible? cloud-ready-indicator)]
        (util/wait-timeout e2ee-password-poll-ms)
        (recur (- remaining-ms e2ee-password-poll-ms)
               (if cloud-ready?
                 (+ cloud-ready-ms e2ee-password-poll-ms)
                 0))))))

(def ^:private graph-current-js
  "Whether the graph `repo` is the app's current graph and it is ready, as
  the first load waits for it (`pw-page/app-ready-state-js`), with no new
  graph dialog left open."
  (str "(repo) => { const s = (" pw-page/app-ready-state-js ")();"
       " return s.ready && s.currentGraph === repo && !document.querySelector('.new-graph'); }"))

(defn- wait-graph-current!
  "Waits until the graph `graph-name` is the app's current graph and ready:
  creating or switching to it ends there."
  [graph-name what]
  (util/wait-for-page-fn!
   (format "%s: graph %s current and ready, its dialog closed (%s)" what graph-name pw-page/app-ready-signal)
   graph-current-js
   (str "logseq_db_" graph-name)))

(defn- new-graph-helper
  [graph-name enable-sync? graph-e2ee?]
  (util/search-and-click "Add a DB graph")
  (w/wait-for "h2:text(\"Create a new graph\")")
  (w/click "input[placeholder=\"your graph name\"]")
  (util/input graph-name)
  (when enable-sync?
    (w/wait-for rtc-sync-toggle {:timeout 3000})
    (w/click rtc-sync-toggle)
    (when-not graph-e2ee?
      (w/wait-for rtc-graph-e2ee-toggle {:timeout 3000})
      (w/click rtc-graph-e2ee-toggle)))

  (w/click new-graph-submit)

  (when enable-sync?
    (maybe-input-e2ee-password)
    (w/wait-for cloud-ready-indicator {:timeout 20000}))

  ;; The app creates and restores the db, makes it current and only then
  ;; closes the dialog: wait for that, not a fixed time, or the next step
  ;; (another new graph) opens a second dialog over this one.
  (wait-graph-current! graph-name "new-graph"))

(defn new-graph
  ([graph-name enable-sync?]
   (new-graph graph-name enable-sync? true))
  ([graph-name enable-sync? graph-e2ee?]
   (new-graph-helper graph-name enable-sync? graph-e2ee?)))

(defn wait-for-remote-graph
  [graph-name]
  (goto-all-graphs)
  (util/repeat-until-visible 5
                             (format "div[data-testid='logseq_db_%s']" graph-name)
                             refresh-all-remote-graphs))

(defn remove-local-graph
  [graph-name]
  (wait-for-remote-graph graph-name)
  (let [action-btn
        (.first (w/-query (format "div[data-testid='logseq_db_%s'] .graph-action-btn" graph-name)))]
    (w/click action-btn)
    (w/click ".delete-local-graph-menu-item")
    (w/click "div[role='alertdialog'] button:text('Confirm')")))

(defn remove-remote-graph
  [graph-name]
  (wait-for-remote-graph graph-name)
  (let [action-btn
        (.first (w/-query (format "div[data-testid='logseq_db_%s'] .graph-action-btn" graph-name)))]
    (w/click action-btn)
    (w/click ".delete-remote-graph-menu-item")
    (w/click "div[role='alertdialog'] button:text('Confirm')")))

(defn switch-graph
  [to-graph-name wait-sync? need-input-password?]
  (goto-all-graphs)
  (w/click (.last (w/-query (format "div[data-testid='logseq_db_%1$s'] span:has-text('%1$s')" to-graph-name))))
  (when wait-sync?
    (when need-input-password? (maybe-input-e2ee-password))
    (w/wait-for cloud-ready-indicator {:timeout 20000}))
  ;; The page title of the graph switched from is visible too: wait for the
  ;; app to have made this one current
  (wait-graph-current! to-graph-name "switch-graph")
  (assert/assert-graph-loaded?))

(defn validate-graph
  []
  (k/esc)
  (k/esc)
  (util/search-and-click "(Dev) Validate current graph")
  (assert/assert-is-visible
   (loc/and ".notifications div.notification-success div"
            (w/get-by-text "Your graph is valid")))
  (when (w/visible? ".notifications div.notification-success .ls-icon-x")
    (w/click ".notifications div.notification-success .ls-icon-x"))
  {:valid? true})
