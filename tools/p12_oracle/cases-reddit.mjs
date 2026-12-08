import assert from 'node:assert/strict';

export const NOW = 1760000000000;
export const GROUPS = Object.freeze({surface:1,args:40,'url-search':160,'thread-id':96,'thread-request':24,'search-format':120,age:60,'thread-format':96,tree:72,'http-status':36,'net-error':12,'json-wire':24,abort:8,'lone-surrogate':10,stepclock:10,hostile:30,'loop-probe':8});
const post = (patch = {}) => ({title:'A post',subreddit:'zig',author:'alice',score:42,num_comments:3,created_utc:NOW / 1000 - 61,permalink:'/r/zig/comments/abc/title/',...patch});
const comment = (patch = {}, children = []) => ({kind:'t1',data:{author:'bob',body:'A comment',score:2,...patch,replies:{data:{children}}}});
const search = (posts = [post()]) => ({data:{children:posts.map(data => ({kind:'t3',data}))}});
const thread = (p = post(), children = [comment()]) => [{data:{children:p === undefined ? [] : [{data:p}]}},{data:{children}}];
const json = value => ({status:200,json:value});
const defaultParams = {action:'search',query:'zig'};

// Independent test transport routes. These are not used to compute tool output.
// Explicit normalized arguments are provided for schema-coercion cases.
function route(p) {
  if (p.action === 'search') {
    const url = new URL(p.subreddit ? `https://www.reddit.com/r/${encodeURIComponent(p.subreddit)}/search.json` : 'https://www.reddit.com/search.json');
    url.searchParams.set('q',p.query);
    url.searchParams.set('limit',String(Math.min(p.limit ?? 10,50)));
    url.searchParams.set('sort',p.sort ?? 'relevance');
    url.searchParams.set('t',p.time ?? 'year');
    if (p.subreddit) url.searchParams.set('restrict_sr','1');
    return url.href;
  }
  if (p.action === 'thread') {
    const id = p.id || (p.url && p.url.match(/\/comments\/([a-z0-9]+)(?:\/|$)/i)?.[1]);
    return id ? `https://www.reddit.com/comments/${encodeURIComponent(id)}.json?limit=${Math.min(p.comment_limit ?? 30,200)}` : null;
  }
  return null;
}
function hasUnpaired(s) { return /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/u.test(s); }

export function redditCases() {
  const cases = [];
  const seen = new Map();
  function add(group,params = defaultParams,response,extra = {}) {
    const i = (seen.get(group) ?? 0) + 1;
    seen.set(group,i);
    const p = extra.normalized ?? params;
    let href = null;
    // encodeURIComponent rejects lone surrogates before fetch; validation-only
    // wrong shapes similarly have no route. All other routing errors are bugs.
    if (p && typeof p === 'object' && !hasUnpaired(JSON.stringify(p).replace(/\\u(d[89a-f][0-9a-f]{2})/gi,(_,n) => String.fromCharCode(parseInt(n,16))))) href = route(p);
    const spec = {id:`${group}-${String(i).padStart(3,'0')}`,group,params,
      responses:[response ?? json(p?.action === 'thread' ? thread() : search())],
      expectedUrl:href,signal:'none',exact:true,...extra};
    delete spec.normalized;
    cases.push(spec);
  }
  add('surface',{action:'thread'});
  const args = [
    [{action:'search'}],[{action:'search',query:''}],[{action:'search',query:null},{action:'search'}],
    [{action:'search',query:5},{action:'search',query:'5'}],[{action:'search',query:true},{action:'search',query:'true'}],
    [{action:'search',query:[]}],[{action:'search',query:{}}],[{action:'missing'}],[{}],
    [{action:null}],[{action:3}],[{action:'thread'}],[{action:'thread',id:123},{action:'thread',id:'123'}],
    [{action:'thread',id:0},{action:'thread',id:'0'}],[{action:'thread',id:''}],[{action:'thread',url:''}],
    [{action:'thread',id:'x',url:'/comments/y/'}],[{action:'thread',id:null,url:'/comments/y/'},{action:'thread',url:'/comments/y/'}],
    [{...defaultParams,limit:'5'},{...defaultParams,limit:5}],[{...defaultParams,limit:2.5}],
    [{...defaultParams,limit:0}],[{...defaultParams,limit:51}],[{...defaultParams,limit:null},{...defaultParams}],
    [{...defaultParams,limit:true},{...defaultParams,limit:1}],[{...defaultParams,limit:'no'}],
    [{...defaultParams,sort:'bad'}],[{...defaultParams,time:'bad'}],[{...defaultParams,sort:null,time:null},{...defaultParams}],
    [{...defaultParams,subreddit:7},{...defaultParams,subreddit:'7'}],[{...defaultParams,subreddit:null},{...defaultParams}],
    [{...defaultParams,extra:{keep:true}}],[{action:'thread',comment_limit:'2.5',id:'x'},{action:'thread',comment_limit:2.5,id:'x'}],
    [{action:'thread',comment_limit:0,id:'x'}],[{action:'thread',comment_limit:201,id:'x'}],
    [{action:'thread',comment_limit:null,id:'x'},{action:'thread',id:'x'}],
    [{action:'thread',url:123},{action:'thread',url:'123'}],[{action:'thread',id:false},{action:'thread',id:'false'}],
    [{action:'SEARCH',query:'zig'}],[{action:['search'],query:'zig'}],[{action:'search',query:'null',id:'ignored'}],
  ];
  for (const [p,normalized] of args) add('args',p,undefined,normalized ? {normalized} : {});

  const subreddits = ['zig','r/zig','a b','a+b','a/b','.','..','...','%','%2e','%2e%2e',"'()!*~",'',' ', '\t','\n','é','日本語','💩','e\u0301','a?b','a#b','a&b','a=b','a:b','a\\b','a@b','a;b','a,b','a|b','a[b]','a{b}','a"b','a<b>','\u0000','\u00a0','\u3000','\ufeff','x'.repeat(2000),'a\r\nb'];
  for (const subreddit of subreddits) add('url-search',{...defaultParams,subreddit});
  const queries = ['',' ','+','%','&','=','?','#','/','\\',"'",'"','*','-','.','_','~','!','(',')','[',']','{','}',':',';','@',',','|','<','>','a+b c','a%20b','a&b=c','q?x#y','a/b\\c','\t','\n','\r\n','\u0000','\u0001','\u007f','é','日本語','中文','العربية','עברית','💩','a😀b','e\u0301','\u00a0','\u3000','\ufeff','\u2028','\u2029','x'.repeat(2000),'\ud83d','\ude00','a\ud83db','a\ude00b'];
  for (const query of queries) add('url-search',{...defaultParams,query},{status:200,json:{data:{children:[]}}},{expectedUrl:route({...defaultParams,query})});
  for (const sort of ['relevance','new','hot','top','comments']) for (const time of ['hour','day','week','month','year','all']) add('url-search',{...defaultParams,sort,time});
  for (const limit of [1,2,2.5,10,49.5,50,51,0,-1,0.5,1e21,null]) add('url-search',{...defaultParams,limit},undefined,{direct:true});
  for (const subreddit of ['a b','a/b','..']) for (const query of ['a+b','&=','#?','é','😀','\n']) add('url-search',{...defaultParams,subreddit,query,sort:'new',time:'all',limit:2.5});

  const urls = [
    '/comments/abc/','/comments/abc','/r/zig/comments/abc/title/','https://www.reddit.com/r/zig/comments/abc/title/',
    'https://old.reddit.com/comments/abc/','https://np.reddit.com/comments/abc/','https://redd.it/abc','https://www.reddit.com/comments/abc.json',
    '/comments/abc?x=1','/comments/abc/?x=1','/comments/abc#x','/comments/abc/#x','/COMMENTS/ABC/','/Comments/AbC',
    '/comments/a_b/','/comments/a-b/','/comments/a.b/','/comments/0/','/comments/123/','/comments/abc123/',
    '/comments//','/comments/','comments/abc/','abc','', '/', '/comments/abc\n','/comments/abc/\n',
    '/comments/abc\r\n','/comments/abc\r','/comments/abc\t','/comments/abc /','/comments/%61/','/comments/é/',
    '/comments/😀/','/comments/abc/comments/def/','/comments/invalid_id/comments/def/','/comments//comments/def/',
    'https://evil.invalid/comments/abc/','ftp://x/comments/abc/','javascript:/comments/abc/','prefix/comments/abc/suffix',
    '?next=/comments/abc/','#/comments/abc/','/comments/abc?next=/comments/def/','//comments/abc/',
    '/x/comments/ABC9/slug.json','/comments/ABC.json/','/comments/abcdef0123456789/','/comments/Z/',
    '/comments/abc\u2028','/comments/abc\u2029','/comments/abc\u0000','/comments/abc/\u0000',
    '/comments/abc%2f','/comments/abc%2Ftitle','/comments/abc/title?x=/comments/def/','https://reddit.com.evil/comments/abc/',
    '/comments/abc//','/comments/abc/../def','/comments/abc/./slug','/comments/abc/💩',' /comments/abc/ ','\n/comments/abc/',
  ];
  for (const url of urls) add('thread-id',{action:'thread',url});
  for (const url of urls.slice(0,16)) add('thread-id',{action:'thread',id:'override',url});
  for (const url of urls.slice(0,16)) add('thread-id',{action:'thread',id:'',url});
  for (const id of ['abc','a/b','a b','%2f',"'()!*~",'💩']) for (const cap of [undefined,2.5,200,201]) add('thread-request',{action:'thread',id,...(cap === undefined ? {} : {comment_limit:cap})},undefined,{direct:cap === 201});

  const texts = ['', ' ', '\t\n','\u00a0','\u3000','\ufeff','one','one\ntwo','one\r\n\r\ntwo','a\t b',' <b>html</b> ','&amp; &lt;',0,false,true,123,[],['a','b'],{},null,'x'.repeat(299),'x'.repeat(300),'x'.repeat(301),'a'.repeat(298)+'😀','a'.repeat(299)+'😀','😀'.repeat(151),'a\u2028b','a\u200bb','a\u0085b','\v\fA\r\nB '];
  const variants = texts.map(selftext => post({selftext,url:'https://outside.invalid/link'}));
  for (const url of ['https://outside.invalid/','https://reddit.com/x','https://www.reddit.com/x','https://notreddit.com/x','https://REDDIT.COM/x','https://example.invalid/?reddit.com','relative/path','','http://reddit.com.evil/',null]) variants.push(post({url}));
  for (const field of ['title','subreddit','author','score','num_comments','created_utc','permalink','selftext']) { const p=post(); delete p[field]; variants.push(p); }
  for (const patch of [{title:null},{title:''},{author:'[deleted]'},{score:null},{num_comments:null},{permalink:null},{created_utc:0},{created_utc:NOW/1000-1.5},{selftext:'\nline\n'},{selftext:['one','two']},{title:['a','b']},{title:{x:1}}]) variants.push(post(patch));
  assert.equal(variants.length,60);
  for (const p of variants) { add('search-format',defaultParams,json(search([p]))); add('search-format',{...defaultParams,limit:1},json(search([p,post({title:'Second post',created_utc:0})]))); }
  const deltas = [-3600,-1,0,0.5,1,59,59.999,60,60.001,61,119,120,3599,3600,3601,172799,172800,172801,2591999,2592000,2592001,31103999,31104000,31104001,315360000,-0.001,1.999,86399,86400,5184000];
  for (const delta of deltas) for (const action of ['search','thread']) {
    const p = post({created_utc:NOW/1000-delta});
    add('age',action==='search' ? defaultParams : {action,id:'abc'},json(action==='search' ? search([p]) : thread(p)));
  }
  const threadPosts = ['', ' ', '\n\n','\u3000','\u00a0','\ufeff','body','a\nb','a\n\n\nb','a\r\nb','<p>x</p>','&amp;',...Array.from({length:3},(_,i) => 'x'.repeat(299+i)),'😀'.repeat(151)].map(selftext => post({selftext,url:'https://outside.invalid/'}));
  for (const url of ['https://outside.invalid/','https://reddit.com/','https://notreddit.com/','https://REDDIT.COM/','',null]) threadPosts.push(post({url}));
  threadPosts.push(post({title:null}),post({author:'[deleted]',created_utc:0}));
  for (const p of threadPosts) for (const comments of [[],[comment()],[comment({body:' a\n\n\nb\r\nc ',score:0})]]) add('thread-format',{action:'thread',id:'abc'},json(thread(p,comments)));
  const listingShapes = [null,[],{},false,0,'x',[null],[{}],[{data:null}],[{data:{}}],[{data:{children:[]}}],[{data:{children:[{}]}}],[{data:{children:[{data:null}]}}],
    [{data:{children:[{data:false}]}}],[{data:{children:[{data:0}]}}],[{data:{children:[{data:''}]}}],
    [thread()[0]],[thread()[0],null],[thread()[0],{}],[thread()[0],{data:{}}],[thread()[0],{data:{children:null}}],
    {'0':thread()[0],'1':thread()[1]},[thread()[0],{data:{children:[]}}],[{data:{children:[{data:{}}, {data:post()}]}}]];
  for (const value of listingShapes) add('thread-format',{action:'thread',id:'shape'},json(value));
  // Render-only synthetic inputs accompany real execute cases, without inflating totals.
  const renderProbes = [
    {content:[]}, {content:[{type:'image',data:'AA==',mimeType:'image/png'}]},
    {isError:true,content:[]}, {isError:true,content:[{type:'image'}]},
    ...[39,40,41,80].map(n => ({content:[{type:'text',text:Array.from({length:n},(_,i)=>`line ${i+1}`).join('\n')}],details:{action:'search',count:n}})),
    {content:[{type:'text',text:'x\n'}],details:{action:'thread',comments:0}},
    {content:[{type:'text',text:'first'},{type:'text',text:'ignored'}],details:{action:'unknown'}},
    {isError:true,content:[{type:'text',text:'error\nmessage'}]},
    {content:[{type:'text',text:''}],details:{action:'search',count:null}},
  ];
  const tf=cases.filter(c=>c.group==='thread-format');
  renderProbes.forEach((renderProbe,i)=>{tf[i].renderProbe=renderProbe;});

  let chain=comment({body:'depth 10'});
  for (let i=9;i>=0;i--) chain=comment({body:`depth ${i}`},[chain]);
  const trees = [[],[comment()],Array.from({length:5},(_,i)=>comment({body:`sibling ${i}`})),[chain],
    [comment({author:'[deleted]'},[comment({body:'kept reply'})])],
    [{kind:'more',data:{body:'not emitted',replies:{data:{children:[comment({body:'more reply'})]}}}}],
    [comment({body:''},[comment({body:'empty parent reply'})])],
    [comment({body:null},[comment({body:'null parent reply'})])],
    [null,comment({author:null,score:null,body:'\n\nA\n\n\nB\n\n\n\nC\r\n'})],
    [{kind:'t1',data:{body:'missing author and score',replies:''}}],
    [comment({body:true}),comment({body:12}),comment({body:['x','y']}),comment({body:{x:1}})],
    Array.from({length:202},(_,i)=>comment({body:`wide ${i}`,score:i}))];
  for (const children of trees) for (const comment_limit of [1,2,2.5,30,199.5,200]) add('tree',{action:'thread',id:'tree',comment_limit},json(thread(post(),children)));
  for (const status of [200,201,202,204,205,301,302,303,304,307,308,400,403,404,429,500,502,503]) for (const variant of [0,1]) {
    const response = variant && status===500 ? {status,bodyError:'terminated'} : {status,text:[204,205,304].includes(status)?'': status<300 ? JSON.stringify(search()) : variant ? '<html>denied\r\n💩</html>'+ (status===503?'x'.repeat(4096):'') : 'HTTP body',headers:variant && status>=300 && status<400 ? {Location:'https://outside.invalid/redirect'} : {}};
    add('http-status',defaultParams,response,{exact:status!==204&&status!==205});
  }
  const failures = [{reject:{name:'TypeError',message:'fetch failed'}},{reject:{name:'Error',message:'connection closed'}},{reject:{name:'AbortError',message:'This operation was aborted'}},{status:200,bodyError:'terminated'},{status:403,bodyError:'terminated'},{status:429,bodyError:'must not read'}];
  for (const response of failures) for (const action of ['search','thread']) add('net-error',action==='search'?defaultParams:{action,id:'abc'},response);
  const wire = ['', '<html>200</html>','{','[1,','{"data":','\ufeff{"data":{"children":[]}}','null','[]','{}','0','true','"x"','{"data":{"children":[]}}','{"data":null}','{"data":{"children":null}}','{"data":{"children":{},"children":[]}}','{"data":{"children":[]},"__proto__":{}}','{"x":01}','{"x":"\\uD800"}','{"x":"\\q"}','{"x":1e400}','{"x":-0}','{"x":1} trailing','{"x":"a\u0001b"}'];
  for (const text of wire) add('json-wire',defaultParams,{status:200,text},{exact:false});
  for (const action of ['search','thread']) for (const [signal,honor] of [['none',true],['live',true],['aborted',true],['aborted',false]]) add('abort',action==='search'?defaultParams:{action,id:'abc'},{...json(action==='search'?search():thread()),abortHonor:honor},{signal});
  for (const lone of ['\ud83d','\ude00']) {
    add('lone-surrogate',defaultParams,json(search([post({title:lone})])));
    add('lone-surrogate',defaultParams,json(search([post({selftext:'x'.repeat(299)+'😀'})])));
    add('lone-surrogate',{action:'thread',id:'abc'},json(thread(post({title:lone}),[comment({body:lone})])));
    add('lone-surrogate',{action:'thread',id:lone});
    add('lone-surrogate',{...defaultParams,subreddit:lone});
  }
  for (const n of [1,2,3,5,10]) for (const delta of [59,3599]) add('stepclock',defaultParams,json(search(Array.from({length:n},(_,i)=>post({title:`clock ${i}`,created_utc:NOW/1000-delta})))),{clock:'step'});
  const hostile = [
    ...[{},'str',3,true].map(children=>[defaultParams,{data:{children}}]),
    [defaultParams,{data:{children:[null]}}],...['title','author','score','permalink'].map(k=>[defaultParams,search([post({[k]:{x:1}})])]),
    ...[{},[],3,true].map(url=>[defaultParams,search([post({url})])]),
    ...[{},[],3,true].map(selftext=>[{action:'thread',id:'abc'},thread(post({selftext}))]),
    ...[{},3,true,'str'].map(children=>[{action:'thread',id:'abc'},[thread()[0],{data:{children}}]]),
    ...[{},3,true,'str'].map(children=>[{action:'thread',id:'abc'},thread(post(),[{kind:'t1',data:{body:'parent',replies:{data:{children}}}}])]),
    ...[false,0,{},[],true].map(body=>[{action:'thread',id:'abc'},thread(post(),[comment({body})])]),
  ];
  for (const [p,value] of hostile) add('hostile',p,json(value),{exact:false});
  for (const [params,response,signal] of [
    [defaultParams,json(search()),'none'],[{action:'thread',id:'abc'},json(thread()),'none'],
    [{action:'thread'},json([]),'none'],[{action:'thread',id:'missing'},json([]),'none'],
    [defaultParams,{status:429,text:'ignored'},'none'],[defaultParams,{status:200,text:'{'},'none'],
    [defaultParams,{...json(search()),abortHonor:true},'aborted'],[{action:'bad'},json(null),'none'],
  ]) add('loop-probe',params,response,{signal,loop:true,exact:false});
  for (const [name,count] of Object.entries(GROUPS)) assert.equal(seen.get(name),count,`${name} count`);
  assert.equal(cases.length,807);
  assert.equal(new Set(cases.map(c=>c.id)).size,cases.length);
  return cases;
}
