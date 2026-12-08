"""Public, deterministic GitHub issue/PR oracle scenarios; no credentials/network."""
import json,sys
from pathlib import Path
root=Path(sys.argv[1]).resolve() if len(sys.argv)>1 else Path(__file__).resolve().parent
root.mkdir(parents=True,exist_ok=True)
PR_FIELDS="title,number,state,isDraft,author,baseRefName,headRefName,headRepositoryOwner,createdAt,mergedAt,closedAt,labels,milestone,additions,deletions,changedFiles,files,commits,reviews,statusCheckRollup,comments,body,closingIssuesReferences,url"
PR_CORE="title,number,state,isDraft,author,baseRefName,headRefName,headRepositoryOwner,createdAt,mergedAt,closedAt,labels,milestone,additions,deletions,changedFiles,files,commits,reviews,comments,body,url"
ISSUE_FIELDS="title,number,state,stateReason,author,createdAt,closedAt,labels,assignees,milestone,comments,body,closedByPullRequestsReferences,url"
def cmd(argv,value=None,**kwargs):return dict(argv=argv,stdout=json.dumps(value,ensure_ascii=False) if value is not None else '',**kwargs)
version=cmd(['gh','--version'],None,stdout_unused=True)
version.pop('stdout_unused');version['stdout']='gh public-fixture\n'
issue=dict(title='Public bug',number=7,state='OPEN',stateReason='REOPENED',author={'login':'alice'},createdAt='2026-01-01',closedAt='',labels=[{'name':'bug'}],assignees=[{'login':'bob'}],milestone={'title':'v1'},body='Reproduce\nthen fix.',comments=[dict(id=9,author={'login':'carol'},createdAt='2026-01-02',body='First comment\nsecond line')],closedByPullRequestsReferences=[dict(number=8,title='Fix bug',url='https://github.com/public/repo/pull/8')])
pull=dict(title='Public change',number=8,state='MERGED',isDraft=True,author={'login':'alice'},baseRefName='main',headRefName='fix',headRepositoryOwner={'login':'fork'},createdAt='2026-01-01',mergedAt='2026-01-03',closedAt='2026-01-03',labels=[{'name':'review'}],milestone=None,additions=8,deletions=3,changedFiles=2,files=[dict(path='src/a.zig',additions=8,deletions=3)],commits=[dict(oid='abcdef123456',messageHeadline='First commit')],reviews=[dict(author={'login':'bob'},state='CHANGES_REQUESTED',body='Old'),dict(author={'login':'bob'},state='APPROVED',body='Now good\nship it')],statusCheckRollup=[dict(name='build',conclusion='SUCCESS'),dict(context='lint',state='FAILURE')],comments=[],body='Public PR body',closingIssuesReferences=[dict(number=7,title='Bug')])
def render(view,kind='pull',**kwargs):return dict(url=f'https://github.com/public/repo/{"pull" if kind=="pull" else "issues"}/{8 if kind=="pull" else 7}',owner='public',repo='repo',kind=kind,number=8 if kind=='pull' else 7,view=view,reviewThreads=[],fallbackNotes=[],**kwargs)
scenarios={
 'parse':dict(mode='parse',urls=[
 'https://www.github.com/public/repo.git/pull/0008/files/extra#discussion_r99',
 'https://github.com/public/repo/issues/7#ISSUECOMMENT-9',
 'https://github.com/pub%6Cic/repo/issues/7','https://github.com/a--b/repo/issues/7',
 'https://github.com/public/repo/issues/7/comments','https://github.com/public/repo/pull/8/unknown',
 'https://github.com/public/repo/pull/9007199254740992','https://else.invalid/public/repo/issues/7',
 'https://github.com/public/repo/issues/0','https://github.com/public/repo/issues/%FF']),
 'render_issue':dict(mode='render',data=render(issue,'issue',anchor='issuecomment-9')),
 'render_pull':dict(mode='render',data=render(pull)),
 'cli_issue':dict(mode='extract',url='https://github.com/public/repo/issues/7#issuecomment-9',commands=[version,cmd(['gh','issue','view','7','--repo','public/repo','--json',ISSUE_FIELDS],issue)]),
 'cli_retry':dict(mode='extract',url='https://github.com/public/repo/pull/8',commands=[version,cmd(['gh','pr','view','8','--repo','public/repo','--json',PR_FIELDS],None,ok=False,stderr='Unknown JSON field: closingIssuesReferences'),cmd(['gh','pr','view','8','--repo','public/repo','--json',PR_CORE],{k:v for k,v in pull.items() if k not in ['closingIssuesReferences','statusCheckRollup']}),cmd(['gh','api','repos/public/repo/pulls/8/comments?per_page=100&page=1'],[])]),
 'config_disabled':dict(mode='extract',url='https://github.com/public/repo/issues/7',config={'githubPrIssue':{'enabled':False}},commands=[]),
}
long_view={**pull,'body':'x'*3999+'\U0001f4a1'+' tail','comments':[dict(id=1,user={'login':'reader'},created_at='now',body='c'*699+'\U0001f4a1'+' end')],'reviews':[dict(author={'login':'bob'},state='APPROVED',body='r'*299+'\U0001f4a1')]}
scenarios['render_utf16']=dict(mode='render',data=render(long_view))
cap_view={**issue,'body':'A'*160000}
scenarios['render_cap']=dict(mode='render',data=render(cap_view,'issue'))
bad_view=cmd(['gh','issue','view','7','--repo','public/repo','--json',ISSUE_FIELDS],None,ok=False,stderr='public auth unavailable')
rest_issue=dict(title='REST issue',number=7,state='open',state_reason='completed',user={'login':'rest-user'},created_at='2026-02-01',closed_at='2026-02-02',labels=[],assignees=[],milestone=None,body='REST body',comments=80)
base='https://api.github.com/repos/public/repo'
scenarios['rest_issue_anchor']=dict(mode='extract',url='https://github.com/public/repo/issues/7#issuecomment-99',commands=[version,bad_view],http=[
 dict(url=base+'/issues/7',body=rest_issue),
 dict(url=base+'/issues/7/comments?per_page=50',body=[dict(id=1,user={'login':'one'},body='Shown',created_at='now')]),
 dict(url=base+'/issues/comments/99',body=dict(id=99,issue_url=base+'/issues/7',user={'login':'anchor'},body='Outside first page',created_at='later'))])
scenarios['rest_foreign_anchor']={**scenarios['rest_issue_anchor'],'http':scenarios['rest_issue_anchor']['http'][:-1]+[dict(url=base+'/issues/comments/99',body=dict(id=99,issue_url=base+'/issues/77',user={'login':'foreign'},body='DO NOT INCLUDE'))]}
scenarios['rest_rate']=dict(mode='extract',url='https://github.com/public/repo/issues/7',commands=[version,bad_view],http=[dict(url=base+'/issues/7',status=403,headers={'x-ratelimit-remaining':'0','x-ratelimit-reset':'12345'},body={})])
threads=[dict(id=i,user={'login':'reviewer'},path='src/main.zig',line=i,body=f'Public thread {i}',pull_request_url=base+'/pulls/8') for i in range(1,301)]
scenarios['cli_threads_bounded']=dict(mode='extract',url='https://github.com/public/repo/pull/8#discussion_r999',commands=[
 version,cmd(['gh','pr','view','8','--repo','public/repo','--json',PR_FIELDS],pull),
 *[cmd(['gh','api',f'repos/public/repo/pulls/8/comments?per_page=100&page={page}'],threads[(page-1)*100:page*100]) for page in range(1,4)],
 cmd(['gh','api','repos/public/repo/pulls/comments/999'],dict(id=999,user={'login':'anchor'},path='src/anchor.zig',original_line=42,body='Outside pagination',pull_request_url=base+'/pulls/8'))])
rest_pull=dict(title='REST pull',number=8,state='open',draft=True,user={'login':'rest-user'},created_at='2026-02-01',closed_at=None,merged_at=None,labels=[],milestone=None,body='REST pull body',comments=75,review_comments=90,additions=10,deletions=2,changed_files=60,base={'ref':'main'},head={'ref':'fix','user':{'login':'fork'}})
scenarios['rest_pull_anchor']=dict(mode='extract',url='https://github.com/public/repo/pull/8#discussion_r999',commands=[{**version,'ok':False}],http=[
 dict(url=base+'/pulls/8',body=rest_pull),
 dict(url=base+'/issues/8/comments?per_page=50',body=[dict(id=1,user={'login':'one'},body='Conversation',created_at='now')]),
 dict(url=base+'/pulls/8/files?per_page=50',body=[dict(filename='src/rest.zig',additions=10,deletions=2)]),
 dict(url=base+'/pulls/8/comments?per_page=50',body=[dict(id=2,user={'login':'reviewer'},path='src/rest.zig',line=3,body='Review')]),
 dict(url=base+'/pulls/comments/999',body=dict(id=999,pull_request_url=base+'/pulls/8',user={'login':'anchor'},path='src/rest.zig',original_line=5,body='Anchored review'))])
scenarios['aborted']=dict(mode='extract',url='https://github.com/public/repo/issues/7',aborted=True,commands=[])
scenarios['abort_cli']=dict(mode='extract',url='https://github.com/public/repo/issues/7',abortAfterCommand=2,commands=[version,cmd(['gh','issue','view','7','--repo','public/repo','--json',ISSUE_FIELDS],issue)])
scenarios['config_nonboolean']=dict(mode='extract',url='https://github.com/public/repo/issues/7',config={'githubPrIssue':{'enabled':'false'}},commands=[version,cmd(['gh','issue','view','7','--repo','public/repo','--json',ISSUE_FIELDS],issue)])
scenarios['config_error']=dict(mode='config_error',url='https://github.com/public/repo/issues/7',config={'githubPrIssue':[]},commands=[])
scenarios['rest_error']=dict(mode='extract',url='https://github.com/public/repo/issues/7',commands=[{**version,'ok':False}],http=[dict(url=base+'/issues/7',error='Public network failure')])
lone={**issue,'title':'Title '+chr(0xd800)+' end','body':'Body '+chr(0xdc00)+' end'}
scenarios['cli_lone']=dict(mode='extract',url='https://github.com/public/repo/issues/7',commands=[version,dict(argv=['gh','issue','view','7','--repo','public/repo','--json',ISSUE_FIELDS],stdout=json.dumps(lone,ensure_ascii=True))])
scenarios['rest_lone']=dict(mode='extract',url='https://github.com/public/repo/issues/7',commands=[{**version,'ok':False}],http=[dict(url=base+'/issues/7',body=json.dumps(lone,ensure_ascii=True)),dict(url=base+'/issues/7/comments?per_page=50',body=[])])
bad_id={**issue,'comments':[dict(id={'toString':None},author={'login':'reader'},body='not a valid ID object')]}
scenarios['render_coercion']=dict(mode='render',data=render(bad_id,'issue'))
scenarios['cli_coercion']=dict(mode='extract',url='https://github.com/public/repo/issues/7',commands=[version,cmd(['gh','issue','view','7','--repo','public/repo','--json',ISSUE_FIELDS],bad_id)])
scenarios['rest_anchor_coercion']=dict(mode='extract',url='https://github.com/public/repo/issues/7#issuecomment-99',commands=[{**version,'ok':False}],http=[
 dict(url=base+'/issues/7',body=rest_issue),
 dict(url=base+'/issues/7/comments?per_page=50',body=[dict(id={'toString':None},user={'login':'reader'},body='not a valid ID object')])])
id_shapes={**issue,'comments':[dict(id=value,user={'login':'reader'},body='I'*701,created_at='now') for value in [{'valueOf':17},[1,None,[2,None],True],False,0,{}]]}
scenarios['render_id_shapes']=dict(mode='render',data=render(id_shapes,'issue'))
scenarios['rest_render_coercion']={**scenarios['rest_anchor_coercion'],'url':'https://github.com/public/repo/issues/7'}
for name,data in scenarios.items():(root/f'{name}.input.json').write_text(json.dumps(data,ensure_ascii=False,indent=2)+'\n')
print(json.dumps({'count':len(scenarios),'names':list(scenarios)}))
