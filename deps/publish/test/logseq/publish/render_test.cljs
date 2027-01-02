(ns logseq.publish.render-test
  (:require [logseq.test-text :refer [sample]]
            [cljs.test :refer [deftest is testing]]
            [logseq.publish.render :as render]))

(defn- block-content->html
  [content]
  (render/render-hiccup
   (render/block-content-nodes {:block/title content} {:uuid->title {} :graph-uuid "g"} 1)))

(deftest published-image-uses-confirmed-variant-widths
  (let [id "10000000-0000-4000-8000-000000000001"
        block {:block/uuid (uuid id) :logseq.property.asset/type "png"}
        base (str "/asset/g/" id)
        small (str base "@1024.png")
        large (str base "@1600.png")]
    (doseq [[variants expected]
            [[nil nil]
             [{"base" 800} nil]
             [{1600 800} (str large " 800w")]
             [{"base" 800 1024 512} (str small " 512w, " base ".png 800w")]
             [{1024 512 1600 800} (str small " 512w, " large " 800w")]
             [{"base" 400 1024 400 1600 400} (str small " 400w")]]]
      (let [[_ attrs] (render/block-display-node
                       block {:graph-uuid "g" :image-variants {id variants}} 1)]
        (is (= (str base ".png") (:src attrs)))
        (is (= expected (:srcset attrs)))))))

(deftest entity-properties-filters-explicitly-hidden-properties
  (testing "property is filtered when ctx marks it hidden"
    (let [entity {:user.property/secret (sample "value")}
          ctx {:property-hidden-by-ident {:user.property/secret true}}
          result (render/entity-properties entity ctx {})]
      (is (nil? (get result :user.property/secret))))))

(deftest entity-properties-filters-built-in-hidden-properties
  (testing "built-in properties with :hide? true are filtered without property entity metadata"
    (let [entity {:logseq.property/created-from-property (sample "some-value")}
          ctx {:property-hidden-by-ident {}}
          result (render/entity-properties entity ctx {})]
      (is (nil? (get result :logseq.property/created-from-property))))))

(deftest filter-tags-removes-built-in-tag-values
  (testing "built-in class keyword tags are removed"
    (let [result (render/filter-tags [:logseq.class/Tag :user.property/custom] {})]
      (is (= [:user.property/custom] result))))
  (testing "built-in class entities are removed"
    (let [entities {1 {:db/ident :logseq.class/Tag}
                    2 {:db/ident :user.property/custom}}
          result (render/filter-tags [1 2] entities)]
      (is (= [2] result)))))

(deftest block-content-nodes-use-auto-dir
  (let [node (render/block-content-nodes
              {:block/title (sample "english then عربي")}
              {:uuid->title {} :graph-uuid "g"}
              1)]
    (is (= "auto" (get-in node [1 :dir])))))

(deftest block-content-from-ref-uses-auto-dir
  (let [node (render/block-content-from-ref
              {"source_block_content" (sample "كلام عربي then english")}
              {:uuid->title {} :graph-uuid "g"})]
    (is (= "auto" (get-in node [1 :dir])))))

(deftest render-properties-use-auto-dir
  (let [props {:user.property/sample (sample "english then عربي")}
        ctx {:property-title-by-ident {}
             :property-type-by-ident {}}
        rendered (render/render-properties props ctx {})
        entry (first (second rendered))
        dd-node (nth entry 2)]
    (is (= :dd.property-value (first dd-node)))
    (is (= "auto" (get-in dd-node [1 :dir])))))

(deftest block-content-nodes-embeds-youtube-shorts-player
  (let [node (render/block-content-nodes
              {:block/title "{{video https://www.youtube.com/shorts/xu9p5ynlhZk}}"}
              {:uuid->title {} :graph-uuid "g"}
              1)
        html (render/render-hiccup node)]
    (is (re-find #"https://www\.youtube\.com/embed/xu9p5ynlhZk" html))))

(deftest block-content-nodes-renders-inline-latex
  (is (= (str "<span class=\"block-text\" dir=\"auto\">" (sample "before <span class=\"math-inline\">x^2</span> after</span>"))
         (block-content->html (sample "before $x^2$ after")))))

(deftest block-content-nodes-renders-displayed-latex-inside-paragraph
  (is (= (str "<span class=\"block-text\" dir=\"auto\">" (sample "a <span class=\"math-inline\" data-display=\"true\">y</span> b</span>"))
         (block-content->html (sample "a $$y$$ b")))))

(deftest block-content-nodes-renders-display-latex-block
  (is (= (str "<div class=\"block-text\" dir=\"auto\"><div class=\"math-block\">" (sample "\\int_0^1 x\\,dx</div></div>"))
         (block-content->html (str "$$" (sample "\\int_0^1 x\\,dx$$"))))))

(deftest block-content-nodes-renders-latex-environments
  (testing "equation environments render their bare content"
    (is (= (str "<div class=\"block-text\" dir=\"auto\"><div class=\"math-block\">" (sample "a=b\n</div></div>"))
           (block-content->html (str "\\begin{equation}\n" (sample "a=b\n\\end{equation}"))))))
  (testing "other environments keep their begin and end"
    (is (= (str "<div class=\"block-text\" dir=\"auto\"><div class=\"math-block\">\\begin{align}\n" (sample "c&amp;=d\n\\end{align}</div></div>"))
           (block-content->html (str "\\begin{align}\n" (sample "c&=d\n\\end{align}")))))))

(deftest block-content-nodes-escapes-latex
  (is (= (str "<span class=\"block-text\" dir=\"auto\"><span class=\"math-inline\">" (sample "a&lt;b &amp; c</span></span>"))
         (block-content->html (str "$" (sample "a<b & c$")))))
  (is (= (str "<div class=\"block-text\" dir=\"auto\"><div class=\"math-block\">" (sample "&lt;img src=x onerror=alert(1)&gt;</div></div>"))
         (block-content->html (str "$$" (sample "<img src=x onerror=alert(1)>$$"))))))
