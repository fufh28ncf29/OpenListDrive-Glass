import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
const script=readFileSync(new URL('../engine-go/internal/api/books.html',import.meta.url),'utf8').split('<script>')[1].split('</script>')[0];
new vm.Script(script);
const ctx=vm.createContext({URL});
vm.runInContext(script.split('const el=id=>')[0],ctx);
const source={bookSourceName:'测试',bookSourceUrl:'https://books.example',searchUrl:'/find?key={{key}}&page={{page}}',
 ruleSearch:{bookList:'$.data[*]',name:'$.name',bookUrl:'$.path'},ruleToc:{chapterList:'$.list',chapterName:'title',chapterUrl:'path'},ruleContent:{content:'$.text'}};
test('Legado deep links and duplicate replacement',()=>{
 const uri='legado://import/bookSource?src='+encodeURIComponent('https://books.example/list.json');
 assert.equal(ctx.importInput(uri),'https://books.example/list.json');
 assert.throws(()=>ctx.importInput('yuedu://import/replaceRule?src=x'));
 const s=ctx.mergeSources([source],ctx.importInput(JSON.stringify([{...source,bookSourceName:'新版'},{...source,searchUrl:'@js:evil()'}])));
 assert.equal(s.sources.length,1);assert.equal(s.sources[0].bookSourceName,'新版');assert.equal(s.skipped,1);
});
test('search to chapter via JSON selectors; no cross-origin or script execution',()=>{
 const s=source;
 assert.equal(ctx.queryURL(s,'a & b',2),'https://books.example/find?key=a%20%26%20b&page=2');
 const postSource={...s,searchUrl:'/search,{"method":"POST","body":"q={{key}}&p={{page}}","charset":"gbk"}'};
 const reqSpec=ctx.parseRequestSpec(postSource.searchUrl,postSource,'三体',2);
 assert.equal(reqSpec.method,'POST');
 assert.equal(reqSpec.body,'q=%E4%B8%89%E4%BD%93&p=2');
 assert.equal(reqSpec.charset,'gbk');
 const [book]=ctx.values({data:[{name:'山',path:'/a'}]},s.ruleSearch.bookList);
 assert.equal(ctx.field(book,s.ruleSearch.name),'山');
 // Legado ##regex##replace and || fallback rules
 assert.equal(ctx.field({text:'正文[广告]结束'},'$.text##\\[广告\\]##'),'正文结束');
 assert.equal(ctx.field({alt:'备选标题'},'$.missing||$.alt'),'备选标题');
 const uri=ctx.link(ctx.field(book,s.ruleSearch.bookUrl),s.bookSourceUrl,s);
 const [chapter]=ctx.values({list:[{title:'一',path:'/one'}]},s.ruleToc.chapterList);
 assert.equal(ctx.link(ctx.field(chapter,s.ruleToc.chapterUrl),uri,s),'https://books.example/one');
 assert.equal(ctx.field({text:'正文'},s.ruleContent.content),'正文');
 assert.throws(()=>ctx.link('https://other.example',uri,s));
 assert.throws(()=>ctx.link('javascript:alert(1)',uri,s));
});
