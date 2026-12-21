(ns logseq.e2e.react-dom-basic-test
  "The app runs on one react-dom: the global `ReactDOM` that floating-ui and
  Radix call (`flushSync`, `createPortal`) is the one the roots
  `ReactDOMClient.createRoot` makes render with, the app's among them. With
  a copy of its own in react-dom/client, `ReactDOM.flushSync` would flush
  none of them, and a popup placed in a frame would move only in the next."
  (:require [clojure.test :refer [deftest testing is use-fixtures]]
            [logseq.e2e.fixtures :as fixtures]
            [wally.main :as w]))

(use-fixtures :once fixtures/open-page)

(def ^:private flush-sync-js
  "Makes a root with `ReactDOMClient.createRoot` and has it render a counter
  and a portal, in `ReactDOM.flushSync`; then, once it has rendered, has the
  counter count, in `ReactDOM.flushSync` too: what the root and the
  portal's container show as each `flushSync` returns."
  "async () => {
     const el = document.createElement('div');
     const portal = document.createElement('div');
     document.body.append(el, portal);
     const root = ReactDOMClient.createRoot(el);
     let setCount;
     function Counter() {
       const [count, set] = React.useState(0);
       setCount = set;
       return React.createElement(React.Fragment, null,
         React.createElement('span', null, 'count ' + count),
         ReactDOM.createPortal(React.createElement('span', null, 'portal ' + count), portal));
     }
     const shown = () => [el.textContent, portal.textContent];
     try {
       ReactDOM.flushSync(() => root.render(React.createElement(Counter)));
       const rendered = shown();
       for (let i = 0; i < 50 && !setCount; i++) await new Promise(r => setTimeout(r, 20));
       ReactDOM.flushSync(() => setCount(1));
       return {rendered, counted: shown()};
     } finally {
       root.unmount();
       el.remove();
       portal.remove();
     }
   }")

(deftest flush-sync-renders-a-root-at-once
  (testing "ReactDOM.flushSync renders what a root made by ReactDOMClient has to, before it returns"
    (let [{:strs [rendered counted]} (w/eval-js flush-sync-js)]
      (is (= ["count 0" "portal 0"] rendered) "the root and its portal rendered in flushSync")
      (is (= ["count 1" "portal 1"] counted) "a state update in flushSync rendered at once"))))
