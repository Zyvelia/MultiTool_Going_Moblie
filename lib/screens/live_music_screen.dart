import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'package:audio_service/audio_service.dart';
import '../services/live_server_client.dart';
import 'remote_watchers_screen.dart';
import '../services/live_music_cache.dart';
import '../services/audio_background.dart';
import '../services/local_audio_source.dart';
import '../services/offline_cache_service.dart';
import '../services/mobile_link_pairing.dart';

class LiveMusicScreen extends StatefulWidget {
  const LiveMusicScreen({super.key,required this.player,this.client});
  final AudioPlayer player;
  final LiveServerClient? client;
  static Future<void> open(BuildContext context,{LiveServerClient? client})async{
    if(mobileLinkAudioActive)return;
    mobileLinkAudioActive=true;
    AudioPlayer? player;
    try{
      if(client==null){
        try{
          client=await MobileLinkPairing.load();
        }catch(_){}
      }
      await releaseLegacyMusicForLink?.call();
      await ensureAudioBackground();
      if(!context.mounted)return;
      final audio=AudioPlayer();player=audio;final endpoint=client;
      await Navigator.of(context).push<void>(MaterialPageRoute(
        builder:(_)=>LiveMusicScreen(player:audio,client:endpoint)));
    }catch(_){
      if(context.mounted)ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content:Text('Could not open Desktop music. Close other playback and retry.')));
    }finally{try{await player?.dispose();}finally{mobileLinkAudioActive=false;}}
  }
  @override
  State<LiveMusicScreen> createState()=>_LiveMusicScreenState();
}
class _LiveMusicScreenState extends State<LiveMusicScreen> with WidgetsBindingObserver{
  final _search=TextEditingController(),_cache=LiveMusicCache();
  final _songs=<Map<String,dynamic>>[],_groups=<Map<String,dynamic>>[];
  final _scroll=ScrollController();
  Map<String,Map<String,dynamic>> _savedByKey={};
  String _view='songs',_sort='title',_query='';
  String? _group;
  int? _total,_groupTotal;
  int _offset=0,_batchDone=0,_batchTotal=0;
  bool _browse=false,_bulk=false,_playlists=false,_playlistEdit=false;
  Map<String,dynamic>? _playlist;
  bool get _playlistView=>_view=='playlists';
  bool get _groupList=>_tab!=1&&_view!='songs'&&_group==null;
  bool get _downloading=>_bulk||_downloadKey!=null;
  final _art=<String,Future<Uint8List?>>{};
  List<Map<String,dynamic>> _downloads=[];
  Map<String,dynamic>? _current,_media;
  bool _stream=false,_control=false,_artwork=false,_busy=false,_more=false,_opening=false;
  bool _foreground=true,_local=false,_statusBusy=false,_cancel=false;
  int _tab=0,_epoch=0;
  String? _error,_downloadKey;
  double _progress=0;
  Timer? _timer;
  LiveServerClient? get api=>widget.client;
  AudioPlayer get p=>widget.player;
  @override
  void initState(){
    super.initState();WidgetsBinding.instance.addObserver(this);
    if(api==null)_tab=1;
    _scroll.addListener(_nearEnd);
    unawaited(_refreshCache());unawaited(_load(reset:true));
    _timer=Timer.periodic(const Duration(seconds:5),(_)=>unawaited(_status()));
  }
  @override
  void didChangeAppLifecycleState(AppLifecycleState state){
    _foreground=state==AppLifecycleState.resumed;
    if(_foreground)unawaited(_status());
  }
  String _message(Object e)=>e is LiveServerException?e.message:
    e is FormatException?e.message:
    e is TimeoutException?'Mobile Link timed out. Confirm the desktop server is Online and Media Center has finished loading.':
    e is SocketException?'Cannot reach the paired PC. Check Tailscale on both devices and Mobile Link port 8790.':
    'Could not load Desktop music. Check Mobile Link diagnostics on the PC.';
  Future<void> _refreshCache()async{
    final list=<Map<String,dynamic>>[];
    try{list.addAll(await _cache.list());}
    catch(_){if(mounted)setState(()=>_error='Cannot read Mobile Link downloads.');}
    // Read the old download manifest locally. Never resolve or contact its server.
    try{
      final legacy=OfflineCacheService.instance;
      await legacy.ensureReady();
      for(final song in legacy.downloadedSongs){
        final file=legacy.localPlayable(song.id)??legacy.localFile(song.id);
        if(file==null||!await file.exists())continue;
        final size=await file.length();
        if(size<=0)continue;
        final art=legacy.artUriFor(song.id);
        list.add({'id':'legacy-${song.id}','key':'legacy-${song.id}','legacyId':song.id,
          'title':song.title,'artist':song.artist,'album':song.album,'duration':song.duration,
          'bytes':size,'mime':mimeForAudioExt(file.path.split('.').last),'localPath':file.path,
          if(art!=null)'artPath':art.toFilePath()});
      }
    }catch(_){if(mounted)setState(()=>_error='Some previous offline downloads could not be read.');}
    list.sort((a,b)=>'${a['title']}'.toLowerCase().compareTo('${b['title']}'.toLowerCase()));
    if(mounted)setState((){_downloads=list;_savedByKey={for(final x in list) x['key'] as String:x};});
  }
  Future<void> _status()async{
    final client=api;
    if(client==null||!mounted||!_foreground||_busy||_opening||_statusBusy)return;
    _statusBusy=true;final epoch=_epoch;
    try{
      final caps=await client.capabilities();final state=await client.state();
      if(!mounted||epoch!=_epoch)return;
      final granted=caps['music_streaming']==true;
      final recovered=granted&&!_stream;
      if(!granted&&!_local)await p.stop();
      if(!mounted||epoch!=_epoch)return;
      setState((){
        _stream=granted;_control=caps['remote_actions']==true;_artwork=caps['music_artwork']==true;
        _media=state['media'] is Map?Map<String,dynamic>.from(state['media'] as Map):null;
        if(!granted){_songs.clear();_groups.clear();_total=null;_groupTotal=null;_more=false;_art.clear();if(!_local)_current=null;}
      });
      if(recovered&&mounted&&epoch==_epoch)await _load(reset:true);
    }catch(e){
      if(!mounted||epoch!=_epoch)return;
      if(!_local){try{await p.stop();}catch(_){}}
      if(mounted&&epoch==_epoch)setState((){
        _stream=false;_control=false;_artwork=false;_media=null;_songs.clear();_groups.clear();_total=null;_groupTotal=null;_more=false;
        _art.clear();if(!_local)_current=null;_error=_message(e);
      });
    }finally{_statusBusy=false;}
  }
  void _nearEnd(){
    if(!mounted||!_foreground||_tab==1||_busy||_opening||_bulk||!_more||!_scroll.hasClients)return;
    if(_scroll.position.extentAfter<480)unawaited(_load(reset:false));
  }
  Future<void> _load({required bool reset})async{
    final client=api;if(client==null||_busy||_opening||_bulk||(!reset&&!_more))return;
    final epoch=++_epoch;
    setState((){
      _busy=true;_error=null;
      if(reset){_songs.clear();_groups.clear();_offset=0;_total=null;_groupTotal=null;
        _more=false;_art.clear();_query=_search.text.trim();}
    });
    try{
      final caps=await client.capabilities();
      final stream=caps['music_streaming']==true,control=caps['remote_actions']==true;
      final browse=caps['music_browse']==true;
      final playlists=caps['music_playlists']==true;
      final playlistView=_playlistView&&playlists;
      final state=await client.state();
      final page=!stream?null:playlistView
        ?(_group==null?await client.playlists():await client.playlistTracks(_group!,
          revision:reset?null:_playlist?['revision'] as String?,offset:_offset))
        :await client.musicLibrary(query:_query,offset:_offset,
          view:browse&&!_playlistView?_view:'songs',group:browse&&!_playlistView?_group:null,sort:browse?_sort:'title');
      if(!mounted||epoch!=_epoch)return;
      if(!stream&&!_local)await p.stop();
      if(!mounted||epoch!=_epoch)return;
      setState((){
        _stream=stream;_control=control;_artwork=caps['music_artwork']==true;
        _browse=browse;_playlists=playlists;_playlistEdit=caps['playlist_edit']==true;
        if((!browse&&!playlistView)||(_playlistView&&!playlists)){_view='songs';_group=null;_sort='title';_playlist=null;}
        _media=state['media'] is Map?Map<String,dynamic>.from(state['media'] as Map):null;
        if(!stream){_songs.clear();_groups.clear();_total=null;_groupTotal=null;_more=false;if(!_local)_current=null;}
        if(page!=null){
          final isGroups=(browse||playlistView)&&_view!='songs'&&_group==null;
          final rows=page[isGroups?(playlistView?'playlists':'groups'):'songs'];
          if(playlistView&&page['playlist'] is Map)_playlist=Map<String,dynamic>.from(page['playlist'] as Map);
          if(rows is! List)throw const FormatException('Invalid library response.');
          final batch=rows.whereType<Map>().map((x)=>Map<String,dynamic>.from(x)).toList();
          final target=isGroups?_groups:_songs;
          final key=isGroups&&!playlistView?'name':'id';
          final seen=target.map((x)=>x[key]).toSet();
          target.addAll(batch.where((x)=>x[key] is String&&seen.add(x[key])));
          _offset+=rows.length;
          _total=playlistView&&isGroups?batch.fold<int>(0,(sum,x)=>sum+(x['count'] is int?x['count'] as int:0)):page['total'] is int?page['total'] as int:null;
          _groupTotal=playlistView&&isGroups?batch.length:page['group_total'] is int?page['group_total'] as int:null;
          _more=page['has_more']==true&&rows.isNotEmpty;
        }else{_error='PC connected, but music sharing is unavailable. Check Media Center and Mobile Link.';}
      });
    }catch(e){if(mounted&&epoch==_epoch)setState((){
      _error=_playlistView?'Playlist request failed. Refresh to retrieve the latest desktop version. '+_message(e):_message(e);if(reset&&!_playlistView){_stream=false;_control=false;} _more=false;
    });}
    finally{if(mounted&&epoch==_epoch)setState(()=>_busy=false);}
  }
  void _browseTo(String view,{String? group}){
    if(_busy||_opening||_bulk)return;
    setState((){_view=view;_group=group;_playlist=null;});
    if(_scroll.hasClients)_scroll.jumpTo(0);
    unawaited(_load(reset:true));
  }
  Future<void> _downloadMatching({bool entireLibrary=false})async{
    final client=api;
    if(client==null||!_stream||_downloading||_busy||_opening)return;
    // Entire-library mode deliberately ignores the active search, browse view, and group.
    final view=entireLibrary?'songs':(_group==null?'songs':_view);
    final group=entireLibrary?null:_group,query=entireLibrary?'':_query,sort=entireLibrary?'title':_sort;
    final playlistRevision=_playlist?['revision'] as String?;
    final description=entireLibrary?'entire desktop music library':view=='playlists'?(_playlist?['name'] as String? ?? 'playlist'):group??(query.isEmpty?'entire library':'current search');
    final yes=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
      title:Text(entireLibrary?'Download entire library?':'Download matching music?'),
      content:Text('Save $description to this phone, including tracks not yet loaded. Downloads run one at a time to keep playback and the interface responsive. Existing downloads will be skipped; available device storage applies.'),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('Cancel')),
      FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('Download'))]));
    if(yes!=true||!mounted||_downloading||_busy||!_stream)return;
    _cancel=false;
    setState((){_bulk=true;_batchDone=0;_batchTotal=_total??0;_progress=0;_error=null;});
    var offset=0;
    try{
      while(mounted&&!_cancel){
        final page=view=='playlists'&&group!=null
          ?await client.playlistTracks(group,revision:playlistRevision,offset:offset)
          :await client.musicLibrary(query:query,offset:offset,view:view,group:group,sort:sort);
        if(!mounted||_cancel)break;
        final rows=page['songs'];
        if(rows is! List)throw const FormatException('Invalid library response.');
        if(page['total'] is int)setState(()=>_batchTotal=page['total'] as int);
        for(final raw in rows){
          if(!mounted||_cancel)break;
          if(raw is! Map)continue;
          final song=Map<String,dynamic>.from(raw);
          final id=song['id'];
          if(id is! String||!LiveServerClient.validTrackId(id))continue;
          if(_saved(song)==null){
            setState((){_downloadKey=id;_progress=0;});
            await _cache.save(client,song,progress:(v){if(mounted)setState(()=>_progress=v);},
              cancelled:()=>!mounted||_cancel);
          }
          if(mounted)setState(()=>_batchDone++);
        }
        offset+=rows.length;
        if(rows.isEmpty||page['has_more']!=true)break;
      }
    }catch(e){if(mounted&&!_cancel)setState(()=>_error=_message(e));}
    finally{
      if(mounted){
        await _refreshCache();
        if(mounted)setState((){_bulk=false;_downloadKey=null;});
      }
    }
  }
  Future<String?> _playlistName(String title,{String initial=''}) async{
    final controller=TextEditingController(text:initial);
    try{
      return await showDialog<String>(context:context,builder:(ctx)=>AlertDialog(
        title:Text(title),content:TextField(controller:controller,maxLength:80,autofocus:true,
          decoration:const InputDecoration(labelText:'Playlist name')),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('Cancel')),
          FilledButton(onPressed:()=>Navigator.pop(ctx,controller.text.trim()),child:const Text('Save'))]));
    }finally{controller.dispose();}
  }
  Future<void> _editPlaylist(String op,{Map<String,dynamic>? item,String? name,String? track,int? direction})async{
    final client=api;
    if(client==null||!_playlistEdit||_busy||_opening||_downloading)return;
    setState((){_opening=true;_error=null;});
    try{
      await client.editPlaylist(op,id:item?['id'] as String?,revision:item?['revision'] as String?,
        name:name,track:track,direction:direction);
      if(mounted&&op=='delete'){setState((){_group=null;_playlist=null;});}
    }catch(e){if(mounted)setState(()=>_error='Playlist edit not confirmed. Refresh and retry. '+_message(e));}
    finally{if(mounted)setState(()=>_opening=false);}
    if(mounted&&_playlistView)await _load(reset:true);
  }
  Future<void> _createPlaylist()async{
    final name=await _playlistName('New playlist');
    if(mounted&&name!=null&&name.isNotEmpty)await _editPlaylist('create',name:name);
  }
  Future<void> _playlistAction(String action,Map<String,dynamic> item)async{
    if(action=='rename'){
      final name=await _playlistName('Rename playlist',initial:item['name'] as String? ?? '');
      if(mounted&&name!=null&&name.isNotEmpty)await _editPlaylist('rename',item:item,name:name);
    }else if(action=='delete'){
      final yes=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
        title:const Text('Delete playlist?'),content:const Text('Remove the playlist on the PC and phone. Music files and downloaded copies are kept.'),
        actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('Cancel')),
          FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('Delete'))]));
      if(mounted&&yes==true)await _editPlaylist('delete',item:item);
    }
  }
  Future<void> _addToPlaylist(Map<String,dynamic> song)async{
    final client=api;
    if(client==null||!_playlistEdit||_opening||_busy||_downloading)return;
    Map<String,dynamic>? picked;
    try{
      final data=await client.playlists();
      if(!mounted)return;
      final rows=(data['playlists'] as List).whereType<Map>().map((x)=>Map<String,dynamic>.from(x)).toList();
      picked=await showDialog<Map<String,dynamic>>(context:context,builder:(ctx)=>SimpleDialog(
        title:const Text('Add to playlist'),
        children:[if(rows.isEmpty)const Padding(padding:EdgeInsets.all(16),child:Text('Create a playlist first.')),
          for(final row in rows)SimpleDialogOption(onPressed:()=>Navigator.pop(ctx,row),child:Text(row['name'] as String))]));
    }catch(e){if(mounted)setState(()=>_error=_message(e));return;}
    if(mounted&&picked!=null)await _editPlaylist('add',item:picked,track:song['id'] as String);
  }
  Widget _trackActions(Map<String,dynamic> song){
    return PopupMenuButton<String>(tooltip:'Track actions',enabled:!_opening&&!_busy&&!_downloading,
      onSelected:(action)async{
        if(action=='download'){await _download(song);return;}
        if(action=='add'){await _addToPlaylist(song);return;}
        final item=_playlist;
        if(item!=null&&_playlistView){
          await _editPlaylist(action=='remove'?'remove':'move',item:item,track:song['id'] as String,
            direction:action=='up'?-1:action=='down'?1:null);
        }
      },
      itemBuilder:(_)=>[
        if(_saved(song)==null)const PopupMenuItem(value:'download',child:Text('Download')),
        if(_playlistEdit)const PopupMenuItem(value:'add',child:Text('Add to playlist')),
        if(_playlistEdit&&_playlistView&&_playlist!=null)...[
          const PopupMenuItem(value:'up',child:Text('Move up')),
          const PopupMenuItem(value:'down',child:Text('Move down')),
          const PopupMenuItem(value:'remove',child:Text('Remove from playlist')),
        ],
      ]);
  }
  Map<String,dynamic>? _saved(Map<String,dynamic> song){
    final client=api,id=song['id'];
    if(client==null||id is! String||!LiveServerClient.validTrackId(id))return null;
    final key=client.musicCacheKey(id);
    return _savedByKey[key];
  }
  Widget _cover(Map<String,dynamic> song,{double size=50}){
    final local=song['artPath']??_saved(song)?['artPath'];
    Widget fallback()=>Icon(Icons.music_note,size:size*0.5);
    final Widget child;
    if(local is String){
      child=Image.file(File(local),fit:BoxFit.cover,cacheWidth:384,errorBuilder:(_,__,___)=>fallback());
    }else{
      final client=api,id=song['id'];
      if(!_artwork||client==null||id is! String||!LiveServerClient.validTrackId(id)){
        child=fallback();
      }else{
        // Defer to the mounted tile; avoid fetching the entire desktop catalog.
        child=_RemoteCover(key:ValueKey(id),load:(){
          if(_art.length>=80&&!_art.containsKey(id))_art.remove(_art.keys.first);
          return _art.putIfAbsent(id,()=>fetchLiveArtwork(client,id));
        },size:size);
      }
    }
    return SizedBox(width:size,height:size,child:ClipRRect(borderRadius:BorderRadius.circular(8),child:child));
  }
  Future<void> _play(Map<String,dynamic> song,{bool offline=false})async{
    if(_opening||_busy)return;
    final local=offline?song:_saved(song),client=api,id=song['id'];
    if(id is! String||(!offline&&!LiveServerClient.validTrackId(id)))return;
    if(_tab==2&&!offline){await _command('play_track',id:id);return;}
    if(local==null&&(!_stream||client==null))return;
    ++_epoch;setState((){_opening=true;_error=null;});
    try{
      await p.stop();if(!mounted)return;
      final art=local?['artPath'];
      final tag=MediaItem(id:(local?['key'] as String?)??id,title:'${song['title']??'Track'}',
        artist:'${song['artist']??''}',album:'${song['album']??''}',artUri:art is String?File(art).uri:null);
      final AudioSource source;
      if(local!=null){
        final file=File(local['localPath'] as String);
        if(!await file.exists())throw const LiveServerException('Downloaded file is missing.');
        source=Platform.isIOS?AudioSource.uri(file.uri,tag:tag):LocalFileAudioSource(file,local['mime'] as String,tag:tag);
      }else{source=LiveRangeAudioSource(client!,id,tag:tag);}
      await p.setAudioSource(source).timeout(const Duration(seconds:30));
      if(!mounted)return;
      setState((){_current=local??song;_local=local!=null;});
      unawaited(p.play().catchError((Object e){if(mounted)setState(()=>_error=_message(e));}));
    }catch(e){
      try{await p.stop();}catch(_){}
      if(mounted)setState((){_current=null;_error=_message(e);});
    }finally{if(mounted)setState(()=>_opening=false);}
  }
  Future<void> _download(Map<String,dynamic> song)async{
    final client=api,id=song['id'];if(client==null||!_stream||_downloading||id is! String)return;
    _cancel=false;setState((){_downloadKey=id;_progress=0;_error=null;});
    try{
      await _cache.save(client,song,progress:(v){if(mounted)setState(()=>_progress=v);},
        cancelled:()=>!mounted||_cancel);
      await _refreshCache();
    }catch(e){if(mounted)setState(()=>_error=_message(e));}
    finally{if(mounted)setState(()=>_downloadKey=null);}
  }
  Future<void> _remove(Map<String,dynamic> song)async{
    if(_downloading||_opening)return;
    if(_local&&_current?['key']==song['key']){
      await p.stop();if(!mounted)return;setState(()=>_current=null);
    }
    try{
      final oldId=song['legacyId'];
      if(oldId is int){await OfflineCacheService.instance.remove(oldId);}
      else{await _cache.remove(song);}
      await _refreshCache();
    }
    catch(_){if(mounted)setState(()=>_error='Could not remove download.');}
  }
  Future<void> _command(String action,{String? id,double? value})async{
    final client=api;if(client==null||!_control||_opening||_busy)return;
    setState((){_opening=true;_error=null;});
    try{await client.musicControl(action,id:id,value:value);}
    catch(e){if(mounted)setState(()=>_error=_message(e));}
    finally{if(mounted){setState(()=>_opening=false);unawaited(_status());}}
  }
  double _num(Object? n)=>n is num&&n.isFinite&&n>=0?n.toDouble():0;
  String _clock(double n){final s=n.toInt();return '${s~/60}:${(s%60).toString().padLeft(2,'0')}';}
  @override
  void dispose(){++_epoch;_cancel=true;_timer?.cancel();WidgetsBinding.instance.removeObserver(this);_search.dispose();_scroll.dispose();super.dispose();}
  @override
  Widget build(BuildContext context){
    final duration=_num(_media?['duration']),position=_num(_media?['position']).clamp(0.0,_num(_media?['duration'])).toDouble();
    final offline=_tab==1,items=offline?_downloads:(_groupList?_groups:_songs);
    final bytes=_downloads.fold<int>(0,(sum,x)=>sum+(x['bytes'] as int));
    return Scaffold(appBar:AppBar(title:const Text('Music Studio'),centerTitle:false,actions:[
      if(api!=null)IconButton(tooltip:'YouTube watchers',icon:const Icon(Icons.subscriptions_outlined),onPressed:()=>Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>RemoteWatchersScreen(client:api!)))),
      IconButton(tooltip:'Refresh',onPressed:_busy||_opening||_bulk?null:(){unawaited(_refreshCache());unawaited(_load(reset:true));},icon:const Icon(Icons.refresh)),
    ]),body:CustomScrollView(controller:_scroll,slivers:[SliverPadding(padding:const EdgeInsets.all(16),sliver:SliverList.list(children:[
      SegmentedButton<int>(segments:const[
        ButtonSegment(value:0,label:Text('Library'),icon:Icon(Icons.library_music)),
        ButtonSegment(value:1,label:Text('Downloads'),icon:Icon(Icons.download)),
        ButtonSegment(value:2,label:Text('PC'),icon:Icon(Icons.computer)),
      ],selected:{_tab},onSelectionChanged:_opening||_busy||_bulk?null:(v)async{
        if(v.first==2){await p.stop();if(!mounted)return;}
        setState(()=>_tab=v.first);
      }),
      const SizedBox(height:12),
      Container(padding:const EdgeInsets.symmetric(horizontal:14,vertical:12),decoration:BoxDecoration(
        color:Theme.of(context).colorScheme.surfaceContainerLow,borderRadius:BorderRadius.circular(16)),
        child:Row(children:[Icon(offline?Icons.offline_pin_outlined:Icons.library_music_rounded,
          color:Theme.of(context).colorScheme.primary),const SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text(offline?'${_downloads.length} tracks saved':'Your music collection',style:Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight:FontWeight.w700)),
          Text(offline?'${(bytes/(1024*1024)).toStringAsFixed(1)} MiB available offline':api==null?'Pair from Mobile Link on the home screen.':_stream?'Desktop library connected':'Desktop library unavailable',
            style:Theme.of(context).textTheme.bodySmall?.copyWith(color:Theme.of(context).colorScheme.onSurfaceVariant))]))])),
      if(!offline&&_total!=null)Text(_groupList?'$_groupTotal groups · $_total tracks':'$_total tracks · ${_songs.length} loaded'),
      if(_error!=null)Padding(padding:const EdgeInsets.symmetric(vertical:8),child:Text(_error!,style:TextStyle(color:Theme.of(context).colorScheme.error))),
      if(_downloading)...[
        if(_bulk)Text('Library download · $_batchDone / $_batchTotal processed',style:Theme.of(context).textTheme.titleSmall),
        if(_downloadKey!=null)Text('Saving current track · ${(_progress*100).round()}%'),
        LinearProgressIndicator(value:_progress),
        TextButton(onPressed:(){_cancel=true;},child:Text('Cancel download · ${(_progress*100).round()}%')),
      ],
      if(_current!=null&&_tab!=2)Container(
        margin:const EdgeInsets.only(top:16,bottom:8),padding:const EdgeInsets.all(18),
        decoration:BoxDecoration(
          borderRadius:BorderRadius.circular(24),
          gradient:LinearGradient(begin:Alignment.topLeft,end:Alignment.bottomRight,
            colors:[Theme.of(context).colorScheme.primaryContainer.withValues(alpha:.92),
              Theme.of(context).colorScheme.surfaceContainerHighest]),
          border:Border.all(color:Theme.of(context).colorScheme.outlineVariant.withValues(alpha:.55))),
        child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          Row(children:[Icon(Icons.graphic_eq,color:Theme.of(context).colorScheme.primary),
            const SizedBox(width:8),Text('NOW PLAYING',style:Theme.of(context).textTheme.labelLarge?.copyWith(letterSpacing:1.4)),
            const Spacer(),if(_local)const Chip(avatar:Icon(Icons.offline_bolt,size:15),label:Text('Offline'))]),
          const SizedBox(height:16),Center(child:ClipRRect(borderRadius:BorderRadius.circular(20),
            child:Container(width:220,height:220,decoration:BoxDecoration(boxShadow:[BoxShadow(
              color:Colors.black.withValues(alpha:.20),blurRadius:24,offset:const Offset(0,10))]),
              child:_cover(_current!,size:220)))),
          const SizedBox(height:18),
          Text('${_current!['title']}',textAlign:TextAlign.center,maxLines:2,overflow:TextOverflow.ellipsis,
            style:Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight:FontWeight.w800)),
          const SizedBox(height:4),Text('${_current!['artist']??'Unknown artist'} · ${_current!['album']??'Unknown album'}',
            textAlign:TextAlign.center,maxLines:1,overflow:TextOverflow.ellipsis,
            style:Theme.of(context).textTheme.bodyMedium?.copyWith(color:Theme.of(context).colorScheme.onSurfaceVariant)),
          StreamBuilder<Duration>(stream:p.positionStream,builder:(context,snapshot){
            final max=(p.duration?.inMilliseconds??0).toDouble(),pos=(snapshot.data?.inMilliseconds??0).toDouble();
            return Column(children:[
              if(max>0)Slider(value:pos.clamp(0.0,max).toDouble(),max:max,
                onChanged:_opening?null:(v)=>unawaited(p.seek(Duration(milliseconds:v.round())).catchError((Object _){}))),
              Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[
                Text(_clock(pos/1000),style:Theme.of(context).textTheme.labelSmall),
                Text(_clock(max/1000),style:Theme.of(context).textTheme.labelSmall)]),
            ]);
          }),
          const SizedBox(height:6),
          Center(child:StreamBuilder<bool>(stream:p.playingStream,builder:(context,snapshot)=>FilledButton(
            style:FilledButton.styleFrom(shape:const CircleBorder(),padding:const EdgeInsets.all(19)),
            onPressed:_opening?null:(){if(p.playing){unawaited(p.pause());}else{unawaited(p.play().catchError((Object e){if(mounted)setState(()=>_error=_message(e));}));}},
            child:Icon(snapshot.data==true?Icons.pause_rounded:Icons.play_arrow_rounded,size:34)))),
          Center(child:Text(_local?'Playing from this phone':'Streaming from your PC',style:Theme.of(context).textTheme.labelSmall)),
        ])),
      if(_tab==2)Card(child:Padding(padding:const EdgeInsets.all(12),child:Column(children:[
        Text('${_media?['title']??'PC playback status not shared'}'),
        if(duration>0)Slider(value:position,max:duration,onChanged:_control&&!_opening?(v){}:null,onChangeEnd:_control&&!_opening?(v)=>_command('seek',value:v):null),
        Text('${_clock(position)} / ${_clock(duration)}'),
        Row(mainAxisAlignment:MainAxisAlignment.center,children:[
          for(final action in ['previous','play','pause','next'])IconButton(tooltip:action,
            onPressed:_control&&!_opening?()=>_command(action):null,
            icon:Icon({'previous':Icons.skip_previous,'play':Icons.play_arrow,'pause':Icons.pause,'next':Icons.skip_next}[action])),
        ]),
      ]))),
      if(!offline&&_stream)...[
        const SizedBox(height:12),
        FilledButton.icon(
          style:FilledButton.styleFrom(minimumSize:const Size.fromHeight(54),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(16))),
          onPressed:_downloading||_busy||_opening?null:()=>_downloadMatching(entireLibrary:true),
          icon:const Icon(Icons.downloading_rounded),label:const Text('Download entire library')),
        if(!_playlistView)TextField(controller:_search,maxLength:200,enabled:!_busy&&!_bulk,
          buildCounter:(context,{required currentLength,required isFocused,required maxLength})=>null,
          textInputAction:TextInputAction.search,onSubmitted:(_)=>_load(reset:true),
          decoration:InputDecoration(labelText:'Search PC library',suffixIcon:IconButton(onPressed:_busy||_bulk?null:()=>_load(reset:true),icon:const Icon(Icons.search)))),
        if(_browse||_playlists)...[
          Wrap(spacing:6,children:[for(final v in ['songs',if(_browse)...['artists','albums','folders'],if(_playlists)'playlists'])
            ChoiceChip(label:Text(v[0].toUpperCase()+v.substring(1)),selected:_view==v,
              onSelected:_busy||_opening||_bulk?null:(_)=>_browseTo(v))]),
          if(_group!=null)TextButton.icon(onPressed:_busy||_bulk?null:()=>_browseTo(_view),
            icon:const Icon(Icons.arrow_back),label:Text(_playlistView?(_playlist?['name'] as String? ?? 'Playlist'):_group!)),
          if(_playlistView&&_group==null&&_playlistEdit)OutlinedButton.icon(onPressed:_busy||_opening||_downloading?null:_createPlaylist,icon:const Icon(Icons.add),label:const Text('New playlist')),
          if(_playlistView)const Text('Shared desktop playlists · refresh after PC edits'),
          if(!_groupList&&!_playlistView)DropdownButton<String>(value:_sort,isExpanded:true,
            items:const [DropdownMenuItem(value:'title',child:Text('Title A–Z')),
              DropdownMenuItem(value:'title_desc',child:Text('Title Z–A')),
              DropdownMenuItem(value:'artist',child:Text('Artist')),
              DropdownMenuItem(value:'album',child:Text('Album')),
              DropdownMenuItem(value:'duration',child:Text('Longest first'))],
            onChanged:_busy||_opening||_bulk?null:(v){if(v!=null){setState(()=>_sort=v);_load(reset:true);}}),
        ],
        if(!_groupList&&!_playlistView) ...[
          const SizedBox(height:4),
          Align(alignment:Alignment.center,child:TextButton.icon(
            onPressed:_downloading||_busy||_opening||!_stream?null:()=>_downloadMatching(),
            icon:const Icon(Icons.filter_alt_outlined,size:18),label:const Text('Download current search / selection'))),
        ],
      ],
    ])),
    SliverPadding(padding:const EdgeInsets.symmetric(horizontal:16),sliver:SliverList(
      delegate:SliverChildBuilderDelegate((context,index){
        final song=items[index];
        if(_groupList)return Card(
          margin:const EdgeInsets.only(bottom:8),clipBehavior:Clip.antiAlias,
          shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(16)),
          child:ListTile(contentPadding:const EdgeInsets.symmetric(horizontal:14,vertical:5),
            leading:Container(width:46,height:46,decoration:BoxDecoration(color:Theme.of(context).colorScheme.primaryContainer,borderRadius:BorderRadius.circular(13)),
              child:Icon(Icons.folder_rounded,color:Theme.of(context).colorScheme.primary)),
            title:Text('${song['name']}',style:const TextStyle(fontWeight:FontWeight.w700)),subtitle:Text('${song['count']} tracks'),
            trailing:_playlistView&&_playlistEdit?PopupMenuButton<String>(enabled:!_busy&&!_opening&&!_downloading,onSelected:(action)=>_playlistAction(action,song),itemBuilder:(_)=>const [PopupMenuItem(value:'rename',child:Text('Rename')),PopupMenuItem(value:'delete',child:Text('Delete playlist'))]):const Icon(Icons.chevron_right),onTap:_busy||_bulk?null:()=>_browseTo(_view,group:song[_playlistView?'id':'name'] as String)));
        return Card(margin:const EdgeInsets.only(bottom:8),clipBehavior:Clip.antiAlias,
          color:Theme.of(context).colorScheme.surfaceContainerLow,
          shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(16)),child:ListTile(
          contentPadding:const EdgeInsets.symmetric(horizontal:12,vertical:5),
          leading:_cover(song,size:56),title:Text('${song['title']??'Track'}',maxLines:1,overflow:TextOverflow.ellipsis,
            style:const TextStyle(fontWeight:FontWeight.w700)),
          subtitle:Text('${song['artist']??'Unknown artist'} · ${song['album']??'Unknown album'}${song['legacyId'] is int?' · Previous download':''}',maxLines:2,overflow:TextOverflow.ellipsis),
          enabled:!_opening&&!_busy&&(_tab!=2||_control),onTap:()=>_play(song,offline:offline),
          trailing:offline?IconButton(tooltip:'Remove download',onPressed:_downloading?null:()=>_remove(song),icon:const Icon(Icons.delete_outline)):
            _playlistEdit?_trackActions(song):_saved(song)!=null?Icon(Icons.check_circle_rounded,color:Theme.of(context).colorScheme.primary):
            IconButton(tooltip:'Save for offline playback',onPressed:_stream&&!_downloading?()=>_download(song):null,icon:const Icon(Icons.download_rounded)),
        ));
      },childCount:items.length))),
    SliverPadding(padding:const EdgeInsets.all(16),sliver:SliverList.list(children:[
      if(!offline&&_more)OutlinedButton(onPressed:_busy||_bulk?null:()=>_load(reset:false),child:const Text('Load more')),
      if(items.isEmpty&&!_busy)Text(offline?'No offline tracks saved. Download songs from Library.':_playlistView?'No playlists or tracks in this view.':'No tracks available. Open Media Center and refresh.'),
      if(_busy||_opening)const Center(child:CircularProgressIndicator()),
      const SizedBox(height:12),
      const Text('Downloads retain original audio and metadata. Covers are saved on this phone. No app-imposed storage or track size limit; available device storage applies. No PC or Tailscale needed for saved tracks. Playback stops when leaving this page.'),
    ])),]));
  }
}
class _RemoteCover extends StatefulWidget{
  const _RemoteCover({super.key,required this.load,required this.size});
  final Future<Uint8List?> Function() load;
  final double size;
  @override
  State<_RemoteCover> createState()=>_RemoteCoverState();
}
class _RemoteCoverState extends State<_RemoteCover>{
  late final Future<Uint8List?> _future=widget.load();
  @override
  Widget build(BuildContext context)=>FutureBuilder<Uint8List?>(future:_future,builder:(_,snapshot){
    final bytes=snapshot.data;
    return bytes==null?Icon(Icons.music_note,size:widget.size*0.5):
      Image.memory(bytes,fit:BoxFit.cover,cacheWidth:384,errorBuilder:(_,__,___)=>Icon(Icons.music_note,size:widget.size*0.5));
  });
}
