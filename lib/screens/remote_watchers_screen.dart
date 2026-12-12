import 'dart:async';
import 'package:flutter/material.dart';
import '../services/live_server_client.dart';

class RemoteWatchersScreen extends StatefulWidget {
  const RemoteWatchersScreen({super.key,required this.client});
  final LiveServerClient client;
  @override
  State<RemoteWatchersScreen> createState()=>_RemoteWatchersState();
}

class _RemoteWatchersState extends State<RemoteWatchersScreen>{
  List<Map<String,dynamic>> _watchers=[],_videos=[];
  Map<String,dynamic>? _selected;
  bool _loading=false,_read=false,_edit=false,_more=false,_busy=false,_automation=false;
  int _page=1;
  String? _message;
  LiveServerClient get api=>widget.client;
  List<Map<String,dynamic>> _rows(Object? x)=>
    x is List?x.whereType<Map>().map((r)=>Map<String,dynamic>.from(r)).toList():[];
  String _error(Object e)=>e is LiveServerException?e.message:'Could not reach the PC. Check Mobile Link and refresh.';
  @override
  void initState(){super.initState();unawaited(_refresh());}
  Future<void> _refresh()async{
    if(_loading)return;
    setState((){_loading=true;_message=null;});
    try{
      final caps=await api.capabilities();
      final read=caps['watchers_read']==true,edit=caps['watchers_edit']==true;
      final data=read?await api.watchers():<String,dynamic>{};
      if(!mounted)return;
      setState((){
        _read=read;_edit=edit;_watchers=_rows(data['watchers']);_busy=data['busy']==true;_automation=data['automation']==true;
        _selected=null;_videos=[];_page=1;_more=false;
        if(!read)_message='Open Media Center → Downloads on the PC. Update the desktop to 6.1.70 and enable music sharing.';
      });
    }catch(e){if(mounted)setState((){_read=false;_edit=false;_watchers=[];_selected=null;_videos=[];_message=_error(e);});}
    finally{if(mounted)setState(()=>_loading=false);}
  }
  Future<void> _review(Map<String,dynamic> watcher,int page)async{
    if(_loading||!_read)return;
    setState((){_loading=true;_message=null;_selected=watcher;_videos=[];_more=false;_page=page;});
    try{
      final data=await api.watcherReview(watcher['id'] as String,watcher['revision'] as String,page);
      if(!mounted)return;
      setState((){_videos=_rows(data['videos']);_more=data['more']==true;
        if(data['watcher'] is Map)_selected=Map<String,dynamic>.from(data['watcher'] as Map);});
    }catch(e){if(mounted)setState(()=>_message=_error(e));}
    finally{if(mounted)setState(()=>_loading=false);}
  }
  Future<bool> _confirm(String title,String body)async=>
    await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:Text(title),content:Text(body),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('Cancel')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('Confirm'))]))==true;
  Future<void> _editWatcher(String op,{Map<String,dynamic>? watcher,String? name,String? url,Map<String,dynamic>? video})async{
    if(_loading||!_edit)return;
    setState((){_loading=true;_message=null;});
    bool refresh=false;
    try{
      final data=await api.watcherEdit(op,id:watcher?['id'] as String?,revision:watcher?['revision'] as String?,
        name:name,url:url,video:video?['id'] as String?);
      if(!mounted)return;
      setState((){
        if(op=='skip'||op=='allow'){
          if(data['watcher'] is Map)_selected=Map<String,dynamic>.from(data['watcher'] as Map);
          // Allowing an item does not imply that a duplicate or blocklist restriction disappeared.
          // Refresh review for fresh eligibility instead of inventing a state.
          _videos=[];_more=false;_message='Saved. Refresh uploads to see current eligibility.';
        }else if(op=='queue'||op=='download'){
          _message=op=='download'?'Download requested on PC. Check the desktop queue for actual status.':'Added to desktop queue.';
          if(video!=null){video['eligible']=false;video['state']='Queued / requested';}
        }else{refresh=true;}
      });
    }catch(e){if(mounted)setState(()=>_message=_error(e));}
    finally{if(mounted)setState(()=>_loading=false);}
    if(mounted&&refresh)await _refresh();
  }
  Future<void> _form({Map<String,dynamic>? watcher})async{
    final name=TextEditingController(text:watcher?['name'] as String? ?? '');
    final url=TextEditingController();
    Map<String,String>? result;
    try{
      result=await showDialog<Map<String,String>>(context:context,builder:(ctx)=>AlertDialog(
        title:Text(watcher==null?'Add watcher':'Rename watcher'),
        content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
          TextField(controller:name,maxLength:120,decoration:const InputDecoration(labelText:'Watcher name')),
          if(watcher==null)...[
            TextField(controller:url,maxLength:1024,keyboardType:TextInputType.url,decoration:const InputDecoration(labelText:'YouTube channel URL')),
            const Text('On the PC, create a matching subfolder under the configured main music folder first. New watchers are paused, use MP3, and inherit local cookie settings.'),
          ],
        ])),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('Cancel')),
          FilledButton(onPressed:()=>Navigator.pop(ctx,{'name':name.text.trim(),'url':url.text.trim()}),child:const Text('Save'))]));
    }finally{name.dispose();url.dispose();}
    if(!mounted||result==null||result['name']!.isEmpty)return;
    await _editWatcher(watcher==null?'add':'rename',watcher:watcher,name:result['name'],url:watcher==null?result['url']:null);
  }
  Future<void> _action(String op,Map<String,dynamic> watcher)async{
    if(op=='rename'){await _form(watcher:watcher);return;}
    if(op=='remove'&&!await _confirm('Remove watcher?','Existing music, download history and queued jobs will remain.'))return;
    if(op=='resume'&&!await _confirm('Resume watcher?','Approve automatic downloads of authorized new uploads into its existing PC folder. Global automation settings still apply.'))return;
    if(mounted)await _editWatcher(op,watcher:watcher);
  }
  Future<void> _videoAction(String op,Map<String,dynamic> video)async{
    final watcher=_selected;if(watcher==null)return;
    if((op=='queue'||op=='download')&&!await _confirm(op=='download'?'Download on PC?':'Queue on PC?',
      'Save only media you own or are authorized to download. The existing watcher folder and preferences will be used.'))return;
    if(mounted)await _editWatcher(op,watcher:watcher,video:video);
  }
  @override
  Widget build(BuildContext context){
    final selected=_selected;
    return Scaffold(
      appBar:AppBar(title:Text(selected==null?'YouTube watchers':selected['name'] as String? ?? 'Uploads'),
        actions:[IconButton(tooltip:'Refresh',icon:const Icon(Icons.refresh),onPressed:_loading?null:()=>selected==null?_refresh():_review(selected,_page))]),
      floatingActionButton:selected==null&&_edit&&!_loading&&!_busy?FloatingActionButton(onPressed:()=>_form(),tooltip:'Add watcher',child:const Icon(Icons.add)):null,
      body:Column(children:[
        if(_loading)const LinearProgressIndicator(),
        if(_message!=null)Padding(padding:const EdgeInsets.all(12),child:Text(_message!)),
        if(selected==null)Padding(padding:const EdgeInsets.all(12),child:Text(_read?
          '${_watchers.length} watchers · Automation ${_automation?'enabled':'paused'}${_busy?' · PC busy':''}${_edit?'':' · Read only'}':'Watcher sharing unavailable')),
        if(selected!=null)Wrap(spacing:8,crossAxisAlignment:WrapCrossAlignment.center,children:[
          TextButton.icon(onPressed:_loading?null:_refresh,icon:const Icon(Icons.arrow_back),label:const Text('Watchers')),
          IconButton(tooltip:'Previous page',onPressed:_loading||_page<=1?null:()=>_review(selected,_page-1),icon:const Icon(Icons.chevron_left)),
          Text('Page $_page'),
          IconButton(tooltip:'Next page',onPressed:_loading||!_more?null:()=>_review(selected,_page+1),icon:const Icon(Icons.chevron_right)),
        ]),
        Expanded(child:ListView.builder(padding:const EdgeInsets.fromLTRB(12,0,12,88),
          itemCount:selected==null?_watchers.length:_videos.length,itemBuilder:(ctx,i){
            if(selected==null){
              final w=_watchers[i];final approved=w['approved']==true;
              return Card(child:ListTile(leading:const Icon(Icons.subscriptions_outlined),
                title:Text('${w['name']}'),subtitle:Text('${w['status']} · ${w['new_count']} new · ${w['format']}\nLast check: ${w['checked_at']??'Never'}'),
                onTap:_loading||_busy?null:()=>_review(w,1),
                trailing:_edit?PopupMenuButton<String>(enabled:!_loading&&!_busy,onSelected:(op)=>_action(op,w),
                  itemBuilder:(_)=>[const PopupMenuItem(value:'rename',child:Text('Rename')),
                    PopupMenuItem(value:approved?'pause':'resume',child:Text(approved?'Pause':'Resume')),
                    const PopupMenuItem(value:'remove',child:Text('Remove'))]):const Icon(Icons.chevron_right)));
            }
            final v=_videos[i],skipped=v['skipped']==true,eligible=v['eligible']==true;
            return Card(child:ListTile(leading:Icon(v['is_new']==true?Icons.fiber_new:Icons.music_video),
              title:Text('${v['title']}'),subtitle:Text('${v['state']} · ${v['duration']} · ${v['date']??''}'),
              trailing:_edit?PopupMenuButton<String>(enabled:!_loading,onSelected:(op)=>_videoAction(op,v),
                itemBuilder:(_)=>[PopupMenuItem(value:skipped?'allow':'skip',child:Text(skipped?'Allow download':'Skip video')),
                  if(eligible)...[const PopupMenuItem(value:'queue',child:Text('Queue on PC')),
                    const PopupMenuItem(value:'download',child:Text('Download on PC'))]]):null));
          })),
      ]),
    );
  }
}
