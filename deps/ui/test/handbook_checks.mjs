import assert from 'node:assert/strict';

export function measureHandbook(root,reference=false) {
  const panel=root.querySelector('.cp__handbooks-popup');
  const measure=element=>{
    const style=getComputedStyle(element),rect=element.getBoundingClientRect();
    return {text:element.textContent.trim(),font:style.fontSize,line:Number.parseFloat(style.lineHeight),
      weight:style.fontWeight,color:style.color,background:style.backgroundColor,
      padding:style.padding,radius:style.borderRadius,
      rect:{x:rect.x,y:rect.y,width:rect.width,height:rect.height}};
  };
  const header=panel.querySelector(reference?'.hd':'#handbook-header');
  const scroll=panel.querySelector(reference?'.cp__handbooks-content':'#handbook-scroll') ||
    root.querySelector(reference?'.cp__handbooks-content':'#handbook-scroll');
  const input=panel.querySelector('input');
  return {viewport:{width:innerWidth,height:innerHeight},panel:measure(panel),header:measure(header),
    title:measure(header.querySelector('h1,[role="heading"]')),
    input:input?{...measure(input),value:input.value,focused:input.ownerDocument.activeElement===input}:null,
    cards:[...panel.querySelectorAll(reference?'.topic-card':'button[id^="handbook-topic-"]')].map(measure),
    categories:[...panel.querySelectorAll(reference?'.category-card':'button[id^="handbook-category-"],#handbook-shortcuts')]
      .filter(element=>element.getBoundingClientRect().height>0).map(measure),
    images:[...panel.querySelectorAll('img')].map(image=>({src:image.currentSrc,
      naturalWidth:image.naturalWidth,naturalHeight:image.naturalHeight,
      width:image.getBoundingClientRect().width,height:image.getBoundingClientRect().height})),
    scroll:{client:scroll.clientHeight,total:scroll.scrollHeight,top:scroll.scrollTop,
      overflow:getComputedStyle(scroll).overflowY,rect:measure(scroll).rect}};
}

export function assertHandbookImages(actual,reference) {
  assert.equal(actual.images.length,reference.images.length,'visible cover count');
  for(const [index,image] of actual.images.entries()) {
    assert.ok(image.naturalWidth>0 && image.naturalHeight>0,`cover ${index} loaded`);
    assert.ok(image.width>0 && image.height>0,`cover ${index} participates in layout`);
    assert.ok(Math.abs(image.width/image.height-image.naturalWidth/image.naturalHeight)<.01,
      `cover ${index} preserves its natural aspect ratio`);
    for(const dimension of ['width','height'])
      assert.ok(Math.abs(image[dimension]-reference.images[index][dimension])<.2,`cover ${index} ${dimension}`);
  }
}

export function assertHandbook(actual,reference) {
  for(const axis of ['width','height'])
    assert.equal(actual.viewport[axis],reference.viewport[axis],`viewport ${axis}`);
  for(const key of ['x','y','width','height'])
    assert.ok(Math.abs(actual.panel.rect[key]-reference.panel.rect[key])<.2,
      `panel ${key}: ${actual.panel.rect[key]} versus ${reference.panel.rect[key]}`);
  for(const key of ['background','radius','color'])
    assert.equal(actual.panel[key],reference.panel[key],`panel ${key}`);
  assert.equal(actual.header.rect.height,reference.header.rect.height,'fixed header height');
  for(const key of ['font','weight','color'])
    assert.equal(actual.title[key],reference.title[key],`header title ${key}`);
  assert.ok(Math.abs(actual.title.line-reference.title.line)<.1,'header title line height');
  assert.equal(actual.input.font,reference.input.font,'search text size');
  assert.ok(actual.scroll.client>0 && actual.scroll.client<actual.panel.rect.height,'bounded body');
  assert.ok(['auto','scroll'].includes(actual.scroll.overflow),'body owns scrolling');
  for(const group of ['cards','categories']) {
    assert.equal(actual[group].length,reference[group].length,`${group} count`);
    for(const [index,item] of actual[group].entries()) {
      const expected=reference[group][index];
      for(const key of ['background','font','weight','color','radius'])
        assert.equal(item[key],expected[key],`${group} ${index} ${key}`);
      for(const key of ['x','y','width','height'])
        // The search input above the cards can round up by half a CSS pixel.
        assert.ok(Math.abs(item.rect[key]-expected.rect[key])<(key==='y' ? .52 : .3),
          `${group} ${index} ${key}: ${item.rect[key]} versus ${expected.rect[key]}`);
    }
  }
}

export function assertHandbookSearch(actual,reference) {
  assert.ok(actual.input && reference.input,'search field exists');
  for(const key of ['x','y','width','height'])
    assert.ok(Math.abs(actual.input.rect[key]-reference.input.rect[key])<(key==='height' ? .51 : .2),
      `search ${key}: ${actual.input.rect[key]} versus ${reference.input.rect[key]}`);
  for(const key of ['font','line','weight','padding','color','background'])
    assert.equal(actual.input[key],reference.input[key],`search ${key}`);
}

export function assertHandbookCleared(actual) {
  assert.equal(actual.input.value,'','clear empties the search');
  assert.equal(actual.input.focused,true,'clear restores input focus');
}

export function measureHandbookCategoryContent(root,reference=false) {
  return [...root.querySelectorAll(reference?'.category-card':'button[id^="handbook-category-"],#handbook-shortcuts')]
    .filter(card=>card.getBoundingClientRect().height>0).map(card=>{
      const bounds=card.getBoundingClientRect();
      const label=card.querySelector(reference?'.text-wrap':'.lui-column');
      const icon=card.querySelector(reference?'svg':'.ui__icon');
      const measure=element=>{const rect=element.getBoundingClientRect(),style=getComputedStyle(element);
        return {x:rect.x-bounds.x,y:rect.y-bounds.y,height:rect.height,
          font:style.fontSize,line:style.lineHeight,align:style.textAlign==='start'?'left':style.textAlign};};
      let opacity=1;for(let node=icon;node!==card;node=node.parentElement)opacity*=Number(getComputedStyle(node).opacity);
      return {icon:{...measure(icon),opacity},fields:[...label.children].map(measure)};
    });
}

export function assertHandbookCategoryContent(actual,reference) {
  assert.equal(actual.length,reference.length,'visible category count');
  for(const [index,card] of actual.entries()) {
    const expected=reference[index];
    assert.equal(card.fields.length,expected.fields.length,`category ${index} field count`);
    assert.equal(card.icon.opacity,expected.icon.opacity,`category ${index} icon opacity`);
    for(const [part,element] of [card.icon,...card.fields].entries()) {
      const target=[expected.icon,...expected.fields][part];
      for(const key of ['x','y','height'])assert.ok(Math.abs(element[key]-target[key])<.3,
        `category ${index} part ${part} ${key}: ${element[key]} versus ${target[key]}`);
      if(part>0)for(const key of ['font','line','align'])assert.equal(element[key],target[key],`category ${index} part ${part} ${key}`);
    }
  }
}

export const handbookCategoryContentReference=[0,1,2].map(()=>({
  icon:{x:12,y:38,height:20,opacity:.2},
  fields:[
    {x:40,y:22.5078125,height:17.5,font:'14px',line:'17.5px',align:'left'},
    {x:40,y:40.0078125,height:19.9921875,font:'12px',line:'16px',align:'left'}
  ]
}));

export function measureHandbookSearchPaint(root) {
  const input=root.querySelector('.cp__handbooks-popup input'),wrapper=input.parentElement;
  const style=getComputedStyle(input),group=getComputedStyle(wrapper);
  const canvas=input.ownerDocument.createElement('canvas');canvas.width=canvas.height=1;
  const context=canvas.getContext('2d');
  const color=value=>{context.clearRect(0,0,1,1);context.fillStyle=value;context.fillRect(0,0,1,1);
    return [...context.getImageData(0,0,1,1).data];};
  const shadows=[];let depth=0,start=0;
  for(let index=0;index<=style.boxShadow.length;index++) {
    const char=style.boxShadow[index];
    if(char==='(')depth++;else if(char===')')depth--;
    if(index===style.boxShadow.length || char===',' && depth===0) {
      const segment=style.boxShadow.slice(start,index).trim();start=index+1;
      const lengths=[...segment.matchAll(/(-?[\d.]+)px/g)].map(match=>Number(match[1]));
      if(lengths.some(value=>value!==0))shadows.push({lengths,
        color:color(segment.replace(/\s-?[\d.]+px/g,'').replace('inset','').trim())});
    }
  }
  return {focused:wrapper.contains(input.ownerDocument.activeElement),background:color(group.backgroundColor),
    border:color(group.borderColor),foreground:color(style.color),borderWidth:group.borderWidth,shadows};
}

export function assertHandbookSearchPaint(actual,reference) {
  for(const key of ['focused','borderWidth'])
    assert.equal(actual[key],reference[key],`search group ${key}`);
  for(const key of ['background','border','foreground'])
    for(let channel=0;channel<4;channel++)assert.equal(actual[key][channel],reference[key][channel],`search ${key} channel ${channel}`);
  assert.equal(actual.shadows.length,reference.shadows.length,'search focus ring count');
  for(const [index,shadow] of actual.shadows.entries())
    for(const key of ['lengths','color']) {
      assert.equal(shadow[key].length,reference.shadows[index][key].length,`search ring ${index} ${key} count`);
      shadow[key].forEach((value,channel)=>assert.equal(value,reference.shadows[index][key][channel],`search ring ${index} ${key} ${channel}`));
    }
}

export const handbookSearchPaintReference={
  light:{
    focused:{focused:true,background:[0,0,0,0],border:[226,226,226,255],foreground:[23,23,23,255],borderWidth:'3px',
      shadows:[{color:[21,93,252,255],lengths:[0,0,0,1]}]},
    blurred:{focused:false,background:[241,241,241,255],border:[255,255,255,255],foreground:[23,23,23,255],borderWidth:'3px',shadows:[]}
  },
  dark:{
    focused:{focused:true,background:[0,43,54,255],border:[18,98,119,255],foreground:[243,244,246,255],borderWidth:'3px',
      shadows:[{color:[21,93,252,255],lengths:[0,0,0,1]}]},
    blurred:{focused:false,background:[0,43,54,255],border:[0,43,54,255],foreground:[243,244,246,255],borderWidth:'3px',shadows:[]}
  }
};

export function measureHandbookArticle(root) {
  const panel=root.querySelector('.cp__handbooks-popup');
  const scroll=panel.querySelector('#handbook-scroll,.cp__handbooks-content');
  return {scrollTop:scroll.scrollTop,nestedParagraphs:panel.querySelectorAll('p p').length,
    codes:[...panel.querySelectorAll('code')].map(element=>element.textContent),
    videoSources:[...panel.querySelectorAll('video')].map(video=>
      video.getAttribute('src') || video.querySelector('source')?.getAttribute('src'))};
}

export function assertHandbookArticle(actual,reference) {
  assert.equal(actual.scrollTop,0,'a newly opened article starts at the top');
  assert.equal(actual.nestedParagraphs,0,'article paragraphs remain siblings after embedded media');
  for (const key of ['videoSources','codes']) {
    assert.equal(actual[key].length,reference[key].length,`article ${key} count`);
    for (const [index,value] of actual[key].entries())
      assert.equal(value,reference[key][index],`article ${key} ${index}`);
  }
}

export function measureHandbookTypography(root) {
  const panel=root.querySelector('.cp__handbooks-popup'),origin=panel.getBoundingClientRect();
  const measure=element=>{
    const rect=element.getBoundingClientRect(),style=getComputedStyle(element);
    return {text:element.textContent.trim(),font:style.fontSize,line:Number.parseFloat(style.lineHeight),
      weight:style.fontWeight,x:rect.x-origin.x,y:rect.y-origin.y,width:rect.width,height:rect.height};
  };
  return {paragraphs:[...panel.querySelectorAll('p')].filter(p=>!p.closest('li')).slice(0,5).map(measure),
    heading:[...panel.querySelectorAll('h3,[aria-level="3"]')].slice(0,1).map(measure),
    lists:[...panel.querySelectorAll('ul,ol')].slice(0,1).map(list=>({
      ...measure(list),items:[...list.children].map(measure)}))};
}

export function measureHandbookArticleHeader(root,reference=false) {
  const panel=root.querySelector('.cp__handbooks-popup'),origin=panel.getBoundingClientRect();
  const header=panel.querySelector(reference?'.hd':'#handbook-header');
  const back=header.querySelector(reference?'h1 button':'#handbook-back');
  const title=back.querySelector(reference?'.title':'.lui-text');
  const range=title.ownerDocument.createRange();
  range.selectNodeContents(title);
  const style=getComputedStyle(title);
  const titleAlign=style.textAlign==='start' ? (style.direction==='rtl'?'right':'left')
    : style.textAlign==='end' ? (style.direction==='rtl'?'left':'right') : style.textAlign;
  const measure=element=>{
    const rect=element.getBoundingClientRect();
    return {x:rect.x-origin.x,y:rect.y-origin.y,width:rect.width,height:rect.height};
  };
  return {back:measure(back),title:measure(title),titleAlign,
    titleInkOffset:range.getBoundingClientRect().x-title.getBoundingClientRect().x,
    icons:[...header.querySelectorAll(reference?'svg':'.ui__icon')].map(measure),
    actions:[...header.querySelectorAll(reference?'a':'#handbook-copy-link,#handbook-close')].map(measure)};
}

export function assertHandbookArticleHeader(actual,reference) {
  assert.equal(actual.titleAlign,reference.titleAlign,'header title text alignment');
  assert.ok(Math.abs(actual.titleInkOffset-reference.titleInkOffset)<.3,'header title ink starts at the reference inset');
  for(const key of ['back','title','icons','actions']) {
    const items=Array.isArray(actual[key])?actual[key]:[actual[key]];
    const expected=Array.isArray(reference[key])?reference[key]:[reference[key]];
    assert.equal(items.length,expected.length,`header ${key} count`);
    for(const [index,item] of items.entries())
      for(const dimension of ['x','y','width','height'])
        assert.ok(Math.abs(item[dimension]-expected[index][dimension])<.3,
          `header ${key} ${index} ${dimension}: ${item[dimension]} versus ${expected[index][dimension]}`);
  }
}

export const handbookArticleHeaderReference={
  titleAlign:'left',titleInkOffset:0,
  back:{x:13,y:13,width:292,height:28},title:{x:39,y:13,width:266,height:28},
  icons:[{x:13,y:18,width:18,height:18},{x:359,y:18,width:18,height:18},{x:389,y:18,width:18,height:18}],
  actions:[{x:359,y:18,width:18,height:18},{x:389,y:18,width:18,height:18}]
};

export function assertHandbookTypography(actual,reference) {
  for(const group of ['paragraphs','heading','lists']) {
    assert.equal(actual[group].length,reference[group].length,`${group} count`);
    for(const [index,item] of actual[group].entries()) {
      const expected=reference[group][index];
      for(const key of ['font','weight']) assert.equal(item[key],expected[key],`${group} ${index} ${key}`);
      for(const key of ['line','x','y','width','height'])
        assert.ok(Math.abs(item[key]-expected[key])<.3,
          `${group} ${index} ${key}: ${item[key]} versus ${expected[key]}`);
      if(group==='lists') {
        assert.equal(item.items.length,expected.items.length,'list item count');
        for(const [i,child] of item.items.entries())
          for(const key of ['x','y','width','height'])
            assert.ok(Math.abs(child[key]-expected.items[i][key])<.3,`list item ${i} ${key}`);
      }
    }
  }
}

export const handbookIntroductionArticleReference={nestedParagraphs:0,codes:[],videoSources:[
  'https://handbooks.pages.dev/assets/2_2_ClickPageRef.mp4',
  'https://handbooks.pages.dev/assets/2_3_ClickBlockRef.mp4',
]};

export const handbookJournalsArticleReference={nestedParagraphs:0,videoSources:[],
  codes:['#hashtag','[[double brackets]]']};

// Measured reference dashboard at 1280x720, light/classic, with no hovered card.
export const handbookDesktopReference = {
  "viewport": {
    "height": 720,
    "width": 1280
  },
  "panel": {
    "rect": {
      "height": 619.1953125,
      "width": 420,
      "x": 828,
      "y": 42.8046875
    },
    "background": "rgb(255, 255, 255)",
    "radius": "8px",
    "color": "rgb(23, 23, 23)"
  },
  "header": {
    "rect": {
      "height": 48,
      "width": 418,
      "x": 829,
      "y": 43.8046875
    }
  },
  "title": {
    "font": "20px",
    "weight": "700",
    "color": "rgb(23, 23, 23)",
    "line": 28
  },
  "input": {
    "rect": {
      "height": 33.5,
      "width": 380,
      "x": 848,
      "y": 100.8046875
    },
    "font": "16px",
    "weight": "500",
    "color": "rgb(23, 23, 23)",
    "line": 16,
    "padding": "7px 24px",
    "background": "rgba(0, 0, 0, 0)"
  },
  "cards": [
    {
      "rect": {
        "height": 97,
        "width": 386,
        "x": 845,
        "y": 195.3046875
      },
      "background": "rgb(247, 247, 247)",
      "font": "14px",
      "weight": "400",
      "color": "rgb(23, 23, 23)",
      "radius": "8px"
    },
    {
      "rect": {
        "height": 86,
        "width": 386,
        "x": 845,
        "y": 300.3046875
      },
      "background": "rgb(247, 247, 247)",
      "font": "14px",
      "weight": "400",
      "color": "rgb(23, 23, 23)",
      "radius": "8px"
    }
  ],
  "categories": [
    {
      "rect": {
        "height": 72,
        "width": 187,
        "x": 845,
        "y": 434.3046875
      },
      "background": "rgb(247, 247, 247)",
      "font": "16px",
      "weight": "400",
      "color": "rgb(23, 23, 23)",
      "radius": "4px"
    },
    {
      "rect": {
        "height": 72,
        "width": 187,
        "x": 1044,
        "y": 434.3046875
      },
      "background": "rgb(247, 247, 247)",
      "font": "16px",
      "weight": "400",
      "color": "rgb(23, 23, 23)",
      "radius": "4px"
    },
    {
      "rect": {
        "height": 72,
        "width": 187,
        "x": 845,
        "y": 518.3046875
      },
      "background": "rgb(247, 247, 247)",
      "font": "16px",
      "weight": "400",
      "color": "rgb(23, 23, 23)",
      "radius": "4px"
    }
  ],
  "images": [
    {
      "width": 70,
      "height": 52.5
    },
    {
      "width": 70,
      "height": 52.5
    }
  ]
};

// Measured introduction article in the 420-point light/classic reference panel.
export const handbookIntroductionTypographyReference={
  "heading": [
    {
      "font": "18px",
      "height": 36,
      "line": 28.0001,
      "text": "Blocks are like paragraphs",
      "weight": "600",
      "width": 386,
      "x": 17,
      "y": 469.796875
    }
  ],
  "lists": [
    {
      "font": "16px",
      "height": 80,
      "items": [
        {
          "font": "16px",
          "height": 24,
          "line": 24,
          "text": "Blocks",
          "weight": "400",
          "width": 366.8046875,
          "x": 36.1953125,
          "y": 314.59375
        },
        {
          "font": "16px",
          "height": 24,
          "line": 24,
          "text": "Pages",
          "weight": "400",
          "width": 366.8046875,
          "x": 36.1953125,
          "y": 342.59375
        },
        {
          "font": "16px",
          "height": 24,
          "line": 24,
          "text": "References",
          "weight": "400",
          "width": 366.8046875,
          "x": 36.1953125,
          "y": 370.59375
        }
      ],
      "line": 24,
      "text": "BlocksPagesReferences",
      "weight": "400",
      "width": 366.8046875,
      "x": 36.1953125,
      "y": 314.59375
    }
  ],
  "paragraphs": [
    {
      "font": "16px",
      "height": 102.40625,
      "line": 25.6,
      "text": "Logseq has many features. When you just get started , you may feel that you need to understand all of them. But, you need less than a handful of features to start getting value from using Logseq.",
      "weight": "400",
      "width": 386,
      "x": 17,
      "y": 136.984375
    },
    {
      "font": "16px",
      "height": 51.203125,
      "line": 25.6,
      "text": "In this part of the onboarding guide, we’ll have a brief look at Logseq’s core concepts:",
      "weight": "400",
      "width": 386,
      "x": 17,
      "y": 251.390625
    },
    {
      "font": "16px",
      "height": 51.203125,
      "line": 25.6,
      "text": "Confused about what these words mean? Let’s define things:",
      "weight": "400",
      "width": 386,
      "x": 17,
      "y": 406.59375
    },
    {
      "font": "16px",
      "height": 153.609375,
      "line": 25.6,
      "text": "Whenever you open Logseq, you always start on the journals section. This is a list of all of your journals pages, showing the most recent date first. In a bit we’ll explain what these pages do exactly, but first we need to take a moment to understand a fundamental concept in Logseq: blocks.",
      "weight": "400",
      "width": 386,
      "x": 17,
      "y": 517.796875
    },
    {
      "font": "16px",
      "height": 128.0078125,
      "line": 25.6,
      "text": "On that page with today’s date, you see a single bullet. This is called a block in Logseq, and it’s the smallest piece of information you can work with in this app. You can compare blocks to paragraphs in a regular text editor.",
      "weight": "400",
      "width": 386,
      "x": 17,
      "y": 683.40625
    }
  ]
};
