/* Converts KaTeX's internal layout tree into backend-independent paint
   commands. Units are root ems; x grows right, y grows up from the math
   baseline. This file is evaluated inside QuickJS by the native host. */
(function () {
  "use strict";

  function has(node, name) {
    return node.classes && node.classes.indexOf(name) >= 0;
  }

  function em(value) {
    if (typeof value !== "string") return 0;
    var n = parseFloat(value);
    return isFinite(n) ? n : 0;
  }

  /* The sizing classes select a TeX font size, independent of the
     largest glyph in the subtree (node.maxFontSize). */
  var fontScales = [0.5, 0.6, 0.7, 0.8, 0.9, 1, 1.2, 1.44, 1.728, 2.074, 2.488];

  function fontScaleOf(node, inherited) {
    if (has(node, "sizing")) {
      for (var i = 0; i < fontScales.length; i++) {
        if (has(node, "size" + (i + 1))) return fontScales[i];
      }
    }
    return inherited;
  }

  function arrowPadding(node, scale, side) {
    if (has(node, "x-arrow-pad")) return 0.5 * scale;
    if (has(node, "cd-arrow-pad")) return (side === "left" ? 0.27778 : 0.55556) * scale;
    return 0;
  }

  function horizontalExtra(node, scale, styleScale) {
    var s = node.style || {};
    return styleScale * (em(s.marginLeft) + em(s.marginRight) +
      em(s.paddingLeft) + em(s.paddingRight)) +
      arrowPadding(node, scale, "left") + arrowPadding(node, scale, "right");
  }

  function horizontalStyleScale(node, scale, operatorMetrics) {
    /* KaTeX emits spacing-node dimensions in the current font's ems. */
    return operatorMetrics || has(node, "mspace") ? scale : 1;
  }

  function explicitWidth(node) {
    var s = node.style || {};
    if (s.width) return em(s.width);
    if (s.minWidth) return em(s.minWidth);
    return 0;
  }

  function isSymbol(node) {
    return typeof node.text === "string" && typeof node.width === "number";
  }

  function isSvg(node) {
    return !!(node.attributes && node.attributes.viewBox);
  }

  function isInvisible(node) {
    return has(node, "katex-mathml") || has(node, "strut") ||
      has(node, "pstrut") || has(node, "vlist-s");
  }

  function fixedDelimiterSize(node) {
    if (has(node, "delimsizing")) {
      for (var size = 1; size <= 4; size++) {
        if (has(node, "size" + size)) return size;
      }
    }
    return 0;
  }

  function delimiterSizeOf(node) {
    if (has(node, "delimsizinginner")) {
      if (has(node, "delim-size1")) return 1;
      if (has(node, "delim-size4")) return 4;
    }
    return fixedDelimiterSize(node);
  }

  function fontOf(node, inheritedDelimiterSize) {
    if (has(node, "large-op")) return "KaTeX_Size2";
    if (has(node, "small-op")) return "KaTeX_Size1";
    var delimiterSize = fixedDelimiterSize(node) || inheritedDelimiterSize;
    if (delimiterSize) return "KaTeX_Size" + delimiterSize;
    if (has(node, "mathbb") || has(node, "textbb") || has(node, "amsrm")) return "KaTeX_AMS";
    if (has(node, "mathnormal") || has(node, "boldsymbol")) return "KaTeX_Math";
    if (has(node, "mathsf") || has(node, "textsf") || has(node, "mathsfit") ||
        has(node, "mathitsf") || has(node, "textitsf")) return "KaTeX_SansSerif";
    if (has(node, "mathtt") || has(node, "texttt")) return "KaTeX_Typewriter";
    if (has(node, "mathcal")) return "KaTeX_Caligraphic";
    if (has(node, "mathfrak") || has(node, "textfrak") || has(node, "mathboldfrak") ||
        has(node, "textboldfrak")) return "KaTeX_Fraktur";
    if (has(node, "mathscr") || has(node, "textscr")) return "KaTeX_Script";
    return "KaTeX_Main";
  }

  function metricFontOf(node) {
    if (has(node, "large-op")) return "Size2-Regular";
    if (has(node, "small-op")) return "Size1-Regular";
    var delimiterSize = fixedDelimiterSize(node);
    if (delimiterSize) return "Size" + delimiterSize + "-Regular";
    if (has(node, "mathbb") || has(node, "textbb") || has(node, "amsrm")) return "AMS-Regular";
    if (has(node, "mathnormal")) return "Math-Italic";
    if (has(node, "boldsymbol")) return "Math-BoldItalic";
    if (has(node, "mathit")) return "Main-Italic";
    if (has(node, "mathbf")) return "Main-Bold";
    if (has(node, "mathsfit") || has(node, "mathitsf") || has(node, "textitsf")) return "SansSerif-Italic";
    if (has(node, "mathboldsf") || has(node, "textboldsf")) return "SansSerif-Bold";
    if (has(node, "mathsf") || has(node, "textsf")) return "SansSerif-Regular";
    if (has(node, "mathtt") || has(node, "texttt")) return "Typewriter-Regular";
    if (has(node, "mathcal")) return "Caligraphic-Regular";
    if (has(node, "mathboldfrak") || has(node, "textboldfrak")) return "Fraktur-Bold";
    if (has(node, "mathfrak") || has(node, "textfrak")) return "Fraktur-Regular";
    if (has(node, "mathscr") || has(node, "textscr")) return "Script-Regular";
    return "Main-Regular";
  }

  var fallbackMetric = [0.32, 1, 0, 0, 1]; // depth, height, italic, skew, width

  function measureSymbols(node, compounds, missing) {
    if (isInvisible(node)) return;
    if (!isSymbol(node)) {
      (node.children || []).forEach(function (child) { measureSymbols(child, compounds, missing); });
      return;
    }
    var text = node.text;
    if (!text || text === "\u200b") return;
    if (text.length === 1 && node.width && !missing.has(text.codePointAt(0))) return;
    var metrics = (globalThis.logseqKatexFontMetrics || {})[metricFontOf(node)] || {};
    var total = 0;
    for (var i = 0; i < text.length;) {
      var cp = text.codePointAt(i);
      var cluster = compounds.find(function (s) { return text.startsWith(s, i); });
      i += cluster ? cluster.length : String.fromCodePoint(cp).length;
      var metric = metrics[cp];
      if (!cluster && metric) total += metric[4];
      else if (!cluster && (cp < 128 || has(node, "cjk_fallback"))) total += node.width;
      else {
        /* Reserve a full em for a system-font grapheme missing from KaTeX. */
        total += fallbackMetric[4];
        node.height = Math.max(node.height, fallbackMetric[1]);
        node.depth = Math.max(node.depth, fallbackMetric[0]);
        node.fallbackInk = true;
        for (var scalar of cluster || String.fromCodePoint(cp)) {
          // KaTeX keys its internal font tables by the first UTF-16 unit.
          var key = scalar.charCodeAt(0);
          if (key >= 128 && !metrics[key]) missing.add(key);
        }
      }
    }
    node.width = total;
  }

  function symbolWidth(node) {
    return node.width * (node.maxFontSize || 0);
  }

  function isZeroWidthBox(node) {
    return has(node, "thinbox") || has(node, "llap") || has(node, "rlap") || has(node, "clap");
  }

  function isLine(node) {
    var attrs = node.attributes || {};
    return attrs.x1 !== undefined && attrs.y1 !== undefined &&
      attrs.x2 !== undefined && attrs.y2 !== undefined;
  }

  function containsLine(node) {
    if (!node) return false;
    if (isLine(node)) return true;
    var children = node.children || [];
    for (var i = 0; i < children.length; i++) {
      if (containsLine(children[i])) return true;
    }
    return false;
  }

  function isStretchySvg(node) {
    if (!isSvg(node)) return false;
    var width = String((node.attributes || {}).width || "");
    return width.charAt(width.length - 1) === "%" || em(width) > 32;
  }

  function containsStretchySvg(node) {
    if (!node) return false;
    if (isStretchySvg(node)) return true;
    var children = node.children || [];
    for (var i = 0; i < children.length; i++) {
      if (containsStretchySvg(children[i])) return true;
    }
    return false;
  }

  function widthOf(node, inheritedScale, operatorMetrics) {
    if (!node || isInvisible(node)) return 0;
    if (isSymbol(node)) {
      /* KaTeX emits the italic correction as a CSS margin on the glyph. */
      return symbolWidth(node) + (operatorMetrics ? node.italic * (node.maxFontSize || 0) : 0);
    }
    if (isZeroWidthBox(node) || isLine(node) || isStretchySvg(node)) return 0;
    if (isSvg(node)) return em((node.attributes || {}).width) * (operatorMetrics ? inheritedScale : 1);
    if (has(node, "nulldelimiter")) return 0.12;
    if (has(node, "frac-line") || has(node, "overline-line") ||
        has(node, "underline-line") || has(node, "hline")) return 0;
    var children = node.children || [];
    var scale = fontScaleOf(node, inheritedScale);
    operatorMetrics = operatorMetrics || has(node, "op-limits");
    var styleScale = horizontalStyleScale(node, scale, operatorMetrics);
    var fixed = explicitWidth(node) * styleScale;
    var i, total = 0;
    if (has(node, "vlist") || has(node, "vlist-r") || has(node, "vlist-t")) {
      for (i = 0; i < children.length; i++) total = Math.max(total, widthOf(children[i], scale, operatorMetrics));
    } else {
      for (i = 0; i < children.length; i++) total += widthOf(children[i], scale, operatorMetrics);
    }
    total += horizontalExtra(node, scale, styleScale);
    /* Explicit spaces can contain a nonbreaking space or use a negative kern. */
    if (has(node, "mspace")) return total;
    if (has(node, "root")) total += 5 / 18 - 10 / 18;
    if (fixed > total) total = fixed;
    return total;
  }

  function childAfterPstrut(wrapper) {
    var children = wrapper.children || [];
    for (var i = 0; i < children.length; i++) {
      if (!has(children[i], "pstrut")) return children[i];
    }
    return null;
  }

  /* KaTeX positions clipped SVG slices using percentages in katex.css.
     They overlap slightly so their edges meet without a visible seam. */
  function stretchySlice(node) {
    if (has(node, "brace-left")) return [0, 0.251];
    if (has(node, "brace-center")) return [0.25, 0.5];
    if (has(node, "brace-right")) return [0.749, 0.251];
    if (has(node, "halfarrow-left")) return [0, 0.502];
    if (has(node, "halfarrow-right")) return [0.498, 0.502];
    return [0, 1];
  }

  function layout(node, x, baseline, out, ctx) {
    if (!node || isInvisible(node)) return;
    var i, children, cursor, child, width;
    var scale = fontScaleOf(node, ctx.fontScale);
    var operatorMetrics = ctx.operatorMetrics || has(node, "op-limits");
    var styleScale = operatorMetrics ? scale : 1;
    if (!out.insideLap && has(node, "mspace") && horizontalExtra(node, scale, scale) < 0) {
      out.hasNegativeSpace = true;
    }
    x += em((node.style || {}).left);

    if (has(node, "llap") || has(node, "rlap") || has(node, "clap")) {
      children = node.children || [];
      for (i = 0; i < children.length; i++) {
        if (has(children[i], "inner")) {
          var innerWidth = widthOf(children[i], scale, operatorMetrics);
          var innerX = x;
          if (has(node, "llap")) innerX = x - innerWidth;
          else if (has(node, "clap")) innerX = x - innerWidth / 2;
          var wasInsideLap = out.insideLap;
          out.insideLap = true;
          layout(children[i], innerX, baseline, out,
            {width: innerWidth, align: ctx.align, svgHeight: ctx.svgHeight,
              fontScale: scale, delimiterSize: ctx.delimiterSize, operatorMetrics: operatorMetrics});
          out.insideLap = wasInsideLap;
          return;
        }
      }
      return;
    }

    if (isLine(node)) {
      var lineHeight = ctx.svgHeight || 1;
      var lineWidth = ctx.width || 0;
      if (lineWidth > 0 && lineHeight > 0) {
        var attrs = node.attributes || {};
        var coord = function (value, total) {
          if (typeof value === "string" && value.charAt(value.length - 1) === "%") {
            return parseFloat(value) * total / 100;
          }
          return em(value);
        };
        var x1 = coord(attrs.x1, lineWidth);
        var y1 = coord(attrs.y1, lineHeight);
        var x2 = coord(attrs.x2, lineWidth);
        var y2 = coord(attrs.y2, lineHeight);
        var stroke = em(attrs["stroke-width"]) || 0.046;
        var dx = x2 - x1;
        var dy = y2 - y1;
        var length = Math.sqrt(dx * dx + dy * dy) || 1;
        var nx = -dy / length * stroke / 2;
        var ny = dx / length * stroke / 2;
        var path = "M" + ((x1 + nx) * 1000) + " " + ((y1 + ny) * 1000) +
          "L" + ((x2 + nx) * 1000) + " " + ((y2 + ny) * 1000) +
          "L" + ((x2 - nx) * 1000) + " " + ((y2 - ny) * 1000) +
          "L" + ((x1 - nx) * 1000) + " " + ((y1 - ny) * 1000) + "Z";
        out.items.push({
          type: "svg",
          x: x,
          y: baseline + lineHeight,
          w: lineWidth,
          h: lineHeight,
          viewBox: [0, 0, lineWidth * 1000, lineHeight * 1000],
          preserve: "none",
          paths: [path]
        });
      }
      return;
    }

    if (isSymbol(node)) {
      if (node.text && node.text !== "\u200b" && (node.style || {}).color !== "transparent") {
        if (operatorMetrics) {
          /* A centered limit can overhang the formula's advance. */
          out.limitMinX = Math.min(out.limitMinX, x);
          out.limitMaxX = Math.max(out.limitMaxX, x + symbolWidth(node));
        }
        var size = node.maxFontSize || 1;
        if (node.fallbackInk) {
          out.height = Math.max(out.height, baseline + node.height * size);
          out.depth = Math.max(out.depth, node.depth * size - baseline);
        }
        out.items.push({
          type: "text",
          x: x,
          y: baseline,
          text: node.text,
          advance: symbolWidth(node),
          rightOverhang: (node.italic || 0) * (node.maxFontSize || 1),
          ascent: (node.height || 0) * size,
          descent: (node.depth || 0) * size,
          insideLap: out.insideLap,
          font: fontOf(node, ctx.delimiterSize),
          size: size,
          italic: has(node, "mathnormal") || has(node, "mathit") || has(node, "boldsymbol") ||
            has(node, "mathsfit") || has(node, "mathitsf") || has(node, "textitsf"),
          bold: has(node, "mathbf") || has(node, "boldsymbol") || has(node, "mathboldfrak") ||
            has(node, "textboldfrak") || has(node, "mathboldsf") || has(node, "textboldsf") ||
            has(node, "textbf")
        });
      }
      return;
    }

    if (has(node, "frac-line") || has(node, "overline-line") ||
        has(node, "underline-line") || has(node, "hline")) {
      out.items.push({
        type: "rule",
        x: x,
        y: baseline,
        w: ctx.width,
        h: Math.max(em((node.style || {}).borderBottomWidth), 0.015)
      });
      return;
    }

    if (isSvg(node)) {
      var paths = [];
      (node.children || []).forEach(function (childNode) {
        if (childNode.alternate) {
          paths.push(childNode.alternate);
        } else if (typeof childNode.toMarkup === "function") {
          var markup = childNode.toMarkup();
          var match = /d="([\s\S]*?)"/.exec(markup);
          if (match) paths.push(match[1]);
        }
      });
      if (paths.length) {
        var box = (node.attributes && node.attributes.viewBox || "0 0 0 0").split(/\s+/).map(Number);
        var svgHeight = em((node.attributes || {}).height) * styleScale || ctx.svgHeight || 1;
        var preserve = (node.attributes || {}).preserveAspectRatio || "xMidYMid meet";
        /* KaTeX emits separate xMin/xMid/xMax slices for stretchy arrows and
           braces. Flattened items have no parent clipping, so crop each very
           wide slice to the same portion its preserveAspectRatio exposes in
           the browser. Percentage-width accents use preserveAspectRatio="none"
           and must keep their full viewBox. */
        if (box.length === 4 && box[3] > 0 && ctx.width > 0 && svgHeight > 0 &&
            preserve.indexOf("slice") !== -1) {
          var fullWidth = box[2];
          box[2] = box[3] * (ctx.width / svgHeight);
          if (preserve.indexOf("xMid") === 0) box[0] += (fullWidth - box[2]) / 2;
          else if (preserve.indexOf("xMax") === 0) box[0] += fullWidth - box[2];
        }
        out.items.push({
          type: "svg",
          x: x,
          y: baseline + svgHeight,
          w: ctx.width,
          h: svgHeight,
          viewBox: box,
          preserve: preserve,
          paths: paths
        });
      }
      return;
    }

    if (has(node, "vlist")) {
      children = node.children || [];
      for (i = 0; i < children.length; i++) {
        var wrapper = children[i];
        if (has(wrapper, "vlist-s")) continue;
        var ws = wrapper.style || {};
        var pstrut = 0;
        (wrapper.children || []).forEach(function (part) {
          if (has(part, "pstrut")) pstrut = em((part.style || {}).height);
        });
        child = childAfterPstrut(wrapper);
        if (!child) continue;
        /* makeVList stores top = -pstrut - bottom - depth, so the child
           baseline is simply -top - pstrut in positive-up coordinates. */
        var childBaseline = baseline - (em(ws.top) + pstrut) * styleScale;
        var childWidth = widthOf(child, scale, operatorMetrics);
        var offset = em(ws.marginLeft) * styleScale;
        var stretchChild = has(child, "stretchy") ||
          has(child, "frac-line") || has(child, "overline-line") ||
          has(child, "underline-line") || has(child, "hline") || has(child, "hide-tail") || isLine(child) || isStretchySvg(child);
        var rowAlign = has(wrapper, "svg-align") ? "left" : ctx.align;
        /* CSS centers the margin box, even when a negative slant margin
           makes the row's advance negative. */
        if (rowAlign === "operator") {
          var rowWidth = childWidth + horizontalExtra(wrapper, scale, styleScale);
          offset += (ctx.width - rowWidth) / 2;
        } else if (!stretchChild && rowAlign === "center") offset += Math.max(0, (ctx.width - childWidth) / 2);
        else if (!stretchChild && rowAlign === "right") offset += Math.max(0, ctx.width - childWidth);
        /* Alignment positions this row. Nested stacks align their own rows. */
        var nextCtx = {width: ctx.width, align: "left", svgHeight: ctx.svgHeight,
          fontScale: scale, operatorMetrics: operatorMetrics};
        if (has(child, "hide-tail")) nextCtx.svgHeight =
          (em((child.style || {}).height) || node.height) * styleScale || 1;
        layout(child, x + offset, childBaseline, out, nextCtx);
      }
      return;
    }

    if (has(node, "vlist-r")) {
      children = node.children || [];
      for (i = 0; i < children.length; i++) {
        if (has(children[i], "vlist")) {
          layout(children[i], x, baseline, out, ctx);
          return;
        }
      }
      return;
    }

    if (has(node, "vlist-t")) {
      children = node.children || [];
      for (i = 0; i < children.length; i++) {
        if (has(children[i], "vlist-r")) {
          layout(children[i], x, baseline, out, ctx);
          return;
        }
      }
      return;
    }

    var top = em((node.style || {}).top);
    var childBaseline = baseline - top;
    var align = ctx.align;
    if (has(node, "mfrac") || has(node, "col-align-c") ||
        has(node, "mover") || has(node, "munder") || has(node, "x-arrow")) align = "center";
    if (has(node, "col-align-r")) align = "right";
    if (has(node, "col-align-l") || has(node, "svg-align")) align = "left";

    children = node.children || [];
    var arrowLeft = arrowPadding(node, scale, "left");
    var arrowRight = arrowPadding(node, scale, "right");
    var startX = x + horizontalStyleScale(node, scale, operatorMetrics) *
      (em((node.style || {}).marginLeft) + em((node.style || {}).paddingLeft)) +
      arrowLeft + (has(node, "root") ? 5 / 18 : 0);
    cursor = startX;
    var lineBaseline = childBaseline;
    var ownWidth = widthOf(node, scale, operatorMetrics) - arrowLeft - arrowRight;
    if (ownWidth === 0 && (containsLine(node) || containsStretchySvg(node)) && ctx.width > 0) ownWidth = ctx.width;
    var nodeSvgHeight = em((node.style || {}).height) * styleScale || ctx.svgHeight;
    if (has(node, "stretchy")) {
      var stretchyWidth = Math.max(ownWidth, ctx.width);
      for (i = 0; i < children.length; i++) {
        var slice = stretchySlice(children[i]);
        layout(children[i], startX + slice[0] * stretchyWidth, childBaseline, out,
          {width: slice[1] * stretchyWidth, align: align, svgHeight: nodeSvgHeight, fontScale: scale,
            operatorMetrics: operatorMetrics});
      }
      return;
    }
    /* KaTeX sets the delimiter font on the span enclosing the glyph. */
    var delimiterSize = delimiterSizeOf(node) || ctx.delimiterSize;
    for (i = 0; i < children.length; i++) {
      child = children[i];
      if (has(child, "newline")) {
        cursor = startX;
        lineBaseline -= 1;
        continue;
      }
      width = widthOf(child, scale, operatorMetrics);
      var childCtx = {width: width, align: align, svgHeight: nodeSvgHeight, fontScale: scale,
        delimiterSize: delimiterSize, operatorMetrics: operatorMetrics};
      if (has(node, "vlist") || has(node, "mfrac")) childCtx.width = ownWidth;
      if (has(node, "op-limits") && has(child, "vlist-t")) childCtx.align = "operator";
      else if (has(node, "hide-tail")) childCtx.width = ctx.width;
      else if (has(child, "frac-line") || has(child, "overline-line") ||
          has(child, "underline-line") || has(child, "hline") ||
          has(child, "hide-tail") || containsLine(child) ||
          (!has(child, "vlist-t") && containsStretchySvg(child))) childCtx.width = ownWidth;
      layout(child, cursor, lineBaseline, out, childCtx);
      cursor += width;
    }
  }

  function findHtml(node) {
    if (!node) return null;
    if (has(node, "katex-html")) return node;
    var children = node.children || [];
    for (var i = 0; i < children.length; i++) {
      var found = findHtml(children[i]);
      if (found) return found;
    }
    return null;
  }

  function layoutTree(node) {
    var html = findHtml(node);
    if (!html) throw new Error("KaTeX HTML tree is missing");
    var out = {items: [], limitMinX: 0, limitMaxX: 0, height: 0, depth: 0};
    var width = widthOf(html, 1);
    layout(html, 0, 0, out, {width: width, align: "left", svgHeight: 1, fontScale: 1});
    var newlineCount = 0;
    (html.children || []).forEach(function (child) {
      if (has(child, "newline")) newlineCount += 1;
    });
    var height = node.height || html.height || 0;
    var depth = (node.depth || html.depth || 0) + newlineCount;
    var minX = out.limitMinX;
    var maxX = Math.max(width, out.limitMaxX);
    var maxY = Math.max(height, out.height);
    var minY = -Math.max(depth, out.depth);
    out.items.forEach(function (item) {
      if (item.type === "text" && out.hasNegativeSpace && !item.insideLap) {
        minX = Math.min(minX, item.x);
        maxX = Math.max(maxX, item.x + item.advance);
      } else if (item.type === "svg" || item.type === "rule") {
        minX = Math.min(minX, item.x);
        maxX = Math.max(maxX, item.x + item.w);
        if (item.type === "svg") {
          maxY = Math.max(maxY, item.y);
          minY = Math.min(minY, item.y - item.h);
        } else {
          maxY = Math.max(maxY, item.y + item.h / 2);
          minY = Math.min(minY, item.y - item.h / 2);
        }
      }
    });
    if (minX < 0) {
      out.items.forEach(function (item) {
        item.x -= minX;
      });
      width -= minX;
      maxX -= minX;
    }
    width = Math.max(width, maxX);
    height = Math.max(height, maxY);
    depth = Math.max(depth, -minY);
    return {
      width: width,
      height: height,
      depth: depth,
      items: out.items
    };
  }

  /* Parse locations and paint nodes are independent KaTeX trees. Only
     associate a glyph when its literal is unique in both trees. */
  function sourceLocations(tex, displayMode) {
    if (!/^(?:[A-Za-z0-9 +()=^_{}\t\r\n]|\\(?:[dt]?frac)(?![a-zA-Z]))+$/.test(tex)) return null;
    var locations = Object.create(null);
    function visit(node) {
      if (node == null) return true;
      switch (node.type) {
      case "ordgroup": return node.body.every(visit);
      case "supsub": return visit(node.base) && visit(node.sub) && visit(node.sup);
      case "genfrac": return visit(node.numer) && visit(node.denom);
      case "mathord":
      case "textord":
      case "atom":
        var loc = node.loc;
        if (!loc || loc.end !== loc.start + 1 ||
            tex.charAt(loc.start) !== node.text) return false;
        locations[node.text] = locations[node.text] === undefined ? loc.start : null;
        return true;
      default: return false;
      }
    }
    return katex.__parse(tex, {displayMode: !!displayMode, strict: false}).every(visit)
      ? locations : null;
  }

  globalThis.logseqKatexLayout = function (tex, displayMode, compounds) {
    var options = {displayMode: !!displayMode, throwOnError: true, strict: false};
    var tree = katex.__renderToDomTree(tex, options);
    var missing = new Set();
    measureSymbols(tree, compounds, missing);
    // KaTeX positions rules during tree construction, before paint bounds exist.
    // Retry only missing glyphs and keep overrides local to this formula.
    if (missing.size) {
      var main = globalThis.logseqKatexFontMetrics["Main-Regular"];
      var extended = Object.create(main);
      missing.forEach(function (key) {
        if (!main[key]) extended[key] = fallbackMetric;
      });
      katex.__setFontMetrics("Main-Regular", extended);
      try {
        tree = katex.__renderToDomTree(tex, options);
        measureSymbols(tree, compounds, missing);
      } finally {
        katex.__setFontMetrics("Main-Regular", main);
      }
    }
    var result = layoutTree(tree);
    var locations = sourceLocations(tex, displayMode);
    if (locations) {
      var counts = Object.create(null);
      result.items.forEach(function (item) {
        if (item.type === "text") counts[item.text] = (counts[item.text] || 0) + 1;
      });
      result.items.forEach(function (item) {
        if (item.type === "text" && counts[item.text] === 1) {
          item.sourceOffset = locations[item.text];
        }
      });
    }
    return JSON.stringify(result);
  };
}());
