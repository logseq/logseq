(ns logseq.e2e.property-basic-test
  (:require [clojure.test :refer [deftest testing is use-fixtures run-test run-tests]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.locator :as loc]
            [logseq.e2e.page :as page]
            [logseq.e2e.util :as util]
            [wally.main :as w]))

(use-fixtures :once fixtures/open-page)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph)

(def ^:private property-types ["Text" "Number" "Date" "Date time" "Checkbox" "URL" "Node"])

(defn add-new-properties
  [title-prefix]
  (b/new-blocks (map #(str title-prefix "-" %) property-types))
  (doseq [property-type property-types]
    (let [property-name (str "p-" title-prefix "-" property-type)]
      (w/click (util/get-by-text (str title-prefix "-" property-type) true))
      (k/press "Control+e")
      (util/input-command "Add property")
      (w/click "input[placeholder]")
      (util/input property-name)
      (w/click (util/get-by-text "New option:" false))
      (assert/assert-is-visible (w/get-by-text "Select a property type"))
      (w/click (loc/and "span" (util/get-by-text property-type true)))
      (case property-type
        "Text" (do
                 (w/click (format ".property-pair:has-text('%s') > .ls-block" property-name))
                 (util/input "Text"))
        "Number" (do (assert/assert-is-visible (format "input[placeholder='%s']" (str "Set " property-name)))
                     (util/input "111")
                     (w/click (w/get-by-text "New option:")))
        ("Date time" "Date") (do
                              (assert/assert-is-visible ".ls-property-dialog")
                              (k/enter)
                              (k/esc))
        "Checkbox" nil
        "URL" nil
        "Node" (do
                 (w/click (w/get-by-text "Skip choosing tag"))
                 (util/input (str title-prefix "-Node-value"))
                 (w/click (w/get-by-text "New option:")))))))

(deftest new-property-test
  (let [title-prefix "new-property-test"]
    (add-new-properties title-prefix)))

(defn- open-tag-add-property
  [tag]
  (page/new-page tag)
  (page/convert-to-tag tag)
  (util/exit-edit)
  ;; open the tag's properties
  (util/repeat-until-visible 5 ".ls-new-property .jtrigger"
                             #(w/click (.first (w/-query ".ls-page-title a.block-control"))))
  (w/click ".ls-new-property .jtrigger")
  (assert/assert-is-visible "input[placeholder='Add property']"))

(deftest tag-property-toolbar-test
  (testing "a tag's new node property gets its type and its tag on the toolbar"
    (let [tag "Meeting-toolbar"
          property-name "attendees-toolbar"
          node-tag "Person-toolbar"]
      (open-tag-add-property tag)
      (util/input property-name)
      (w/click (w/get-by-text "New option:"))
      (assert/assert-is-visible (format ".ls-property-add.is-toolbar:has-text('%s')" property-name))
      (assert/assert-is-visible (w/get-by-text "Select a property type"))
      (w/click (loc/and "span" (util/get-by-text "Node" true)))
      (assert/assert-is-visible (w/get-by-text "Filter nodes by tag"))
      (assert/assert-is-visible ".ls-property-tag-filter")
      (assert/assert-is-visible (w/get-by-text "Skip choosing tag"))
      ;; not on the tag before its tag filter is chosen
      (assert/assert-have-count (format ".property-k:text('%s')" property-name) 0)
      (util/input node-tag)
      (w/click (w/get-by-text "New option:"))
      (assert/assert-is-visible (format ".property-k:text('%s')" property-name))
      (assert/assert-have-count ".ls-property-add.is-toolbar" 0)
      (page/goto-page node-tag)
      (assert/assert-is-visible ".ls-page-icon")))

  (testing "Esc while choosing the tag closes the toolbar and keeps the property"
    (let [tag "Meeting-toolbar-esc"
          property-name "organizer-toolbar"]
      (open-tag-add-property tag)
      (util/input property-name)
      (w/click (w/get-by-text "New option:"))
      (w/click (loc/and "span" (util/get-by-text "Node" true)))
      (assert/assert-is-visible ".ls-property-tag-filter")
      (k/esc)
      (assert/assert-have-count ".ls-property-add" 0)
      (assert/assert-is-visible (format ".property-k:text('%s')" property-name)))))

(defn- set-theme!
  [mode color]
  (w/eval-js
   "([mode, color]) => {
      logseq.api.set_state_from_store(['ui/system-theme?'], false);
      logseq.api.set_theme_mode(mode);
      logseq.api.set_state_from_store(['ui/radix-color'], color);
    }"
   [mode color])
  (util/wait-timeout 300))

(defn- rendered-contrast
  "WCAG contrast of the text in `locator` with what's under it, from its
  rendered pixels: the background is the most common colour there, the text
  the pixel farthest from it in luminance."
  [locator]
  (let [png (.encodeToString (java.util.Base64/getEncoder) (.screenshot locator))]
    (w/eval-js
     "async (png) => {
        const img = await createImageBitmap(await (await fetch('data:image/png;base64,' + png)).blob());
        const canvas = new OffscreenCanvas(img.width, img.height);
        const ctx = canvas.getContext('2d');
        ctx.drawImage(img, 0, 0);
        const d = ctx.getImageData(0, 0, img.width, img.height).data;
        const lin = v => (v /= 255) <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
        const lum = i => 0.2126 * lin(d[i]) + 0.7152 * lin(d[i + 1]) + 0.0722 * lin(d[i + 2]);
        const counts = new Map();
        for (let i = 0; i < d.length; i += 4) {
          const k = (d[i] << 16) | (d[i + 1] << 8) | d[i + 2];
          counts.set(k, (counts.get(k) || 0) + 1);
        }
        const bg = [...counts.entries()].sort((a, b) => b[1] - a[1])[0][0];
        const lb = 0.2126 * lin(bg >> 16) + 0.7152 * lin((bg >> 8) & 255) + 0.0722 * lin(bg & 255);
        let best = 1;
        for (let i = 0; i < d.length; i += 4) {
          const lt = lum(i);
          best = Math.max(best, (Math.max(lt, lb) + 0.05) / (Math.min(lt, lb) + 0.05));
        }
        return best;
      }"
     png)))

(deftest new-option-name-reads-on-the-chosen-row
  (testing "the chosen \"New option: “…”\" row's quoted name reads at 4.5:1 or more in light, dark and teal"
    ;; as stored (the page shows the Logseq accent for none set)
    (let [[mode color system?] (w/eval-js "() => [logseq.api.get_state_from_store('ui/theme'),
                                                  logseq.api.get_state_from_store('ui/radix-color'),
                                                  logseq.api.get_state_from_store('ui/system-theme?')]")]
      (try
        (doseq [[mode' color'] [["light" "logseq"] ["dark" "none"] ["dark" "logseq"]]]
          ;; before the picker opens: its list records the surface it's on once
          (set-theme! mode' color')
          (b/new-blocks [(str "contrast " mode' " " color')])
          (util/input-command "Add property")
          (w/click "input[placeholder]")
          (util/input "zq-attendees")
          (let [quoted (.first (w/-query "#ui__ac .menu-link.chosen:has-text('New option:') [class~='text-gray-11']"))]
            (assert/assert-is-visible quoted)
            (let [ratio (rendered-contrast quoted)]
              (is (<= 4.5 ratio) (str mode' "/" color' ": " ratio ":1"))))
          (k/esc)
          (assert/assert-have-count ".ls-property-add" 0)
          (util/exit-edit))
        (finally
          (set-theme! mode color)
          (w/eval-js "(s) => logseq.api.set_state_from_store(['ui/system-theme?'], s)" system?))))))
