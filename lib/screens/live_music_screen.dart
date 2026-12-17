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
  Future<void>? _audioWarmup;
  String? _error,_downloadKey;
  String _filterArtist='',_filterAlbum='',_filterTitle='';
  bool _shuffle=false;
  LoopMode _repeatMode=LoopMode.off;
  double _progress=0;
  Timer? _timer;
  LiveServerClient? get api=>widget.client;
  AudioPlayer get p=>widget.player;
  @override
  void initState(){
    super.initState();WidgetsBinding.instance.addObserver(this);
    if(api==null)_tab=1;
    _scroll.addListener(_nearEnd);
    // Warm the audio session while the library loads, not after the first tap.
    _audioWarmup=activateMusicAudioSession().catchError((Object e){debugPrint('Audio session warm-up failed: $e');});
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
    ++_epoch;final playEpoch=_epoch;setState((){_opening=true;_error=null;});
    try{
      // Replacing the source stops the previous item; an explicit stop adds latency
      // and can interrupt the new selection on slower devices.
      await (_audioWarmup??=activateMusicAudioSession());
      final candidates=_filtered(offline?_downloads:_songs);
      final queue=List<Map<String,dynamic>>.of(candidates.isEmpty?<Map<String,dynamic>>[song]:candidates);
      if(!queue.any((x)=>x['id']==song['id']))queue.insert(0,song);
      final sources=<AudioSource>[];
      var selectedSourceIndex=0;
      // Resolve cached-file existence checks concurrently instead of serial disk I/O.
      final resolved=await Future.wait(queue.map((item)async{
        final cached=offline?item:_saved(item);
        if(cached==null)return (item:item,cached:cached,valid:true);
        final path=cached['localPath'];
        final valid=path is String&&await File(path).exists();
        return (item:item,cached:cached,valid:valid);
      }));
      for(final entry in resolved){
        if(playEpoch!=_epoch||!mounted)return;
        final item=entry.item,cached=entry.cached;
        final trackId=item['id'];
        if(trackId is! String||!entry.valid)continue;
        final art=cached?['artPath'];
        final tag=MediaItem(id:(cached?['key'] as String?)??trackId,title:'${item['title']??'Track'}',
          artist:'${item['artist']??''}',album:'${item['album']??''}',artUri:art is String?File(art).uri:null);
        if(cached!=null){
          final file=File(cached['localPath'] as String);
          if(item['id']==song['id'])selectedSourceIndex=sources.length;
          sources.add(Platform.isIOS?AudioSource.uri(file.uri,tag:tag):LocalFileAudioSource(file,cached['mime'] as String,tag:tag));
        }else if(client!=null&&_stream&&LiveServerClient.validTrackId(trackId)){
          if(item['id']==song['id'])selectedSourceIndex=sources.length;
          sources.add(LiveRangeAudioSource(client,trackId,tag:tag));
        }
      }
      if(sources.isEmpty)throw const LiveServerException('No playable tracks in this selection.');
      final source=sources.length==1?sources.first:ConcatenatingAudioSource(children:sources);
      final initialIndex=selectedSourceIndex.clamp(0,sources.length-1);
      // Attach the queue without waiting for the first network buffer. Playback
      // starts immediately below and loads audio asynchronously.
      await p.setAudioSource(source,initialIndex:initialIndex, preload:false).timeout(const Duration(seconds:30));
      if(playEpoch!=_epoch||!mounted)return;
      await p.setShuffleModeEnabled(_shuffle);
      await p.setLoopMode(_repeatMode);
      if(!mounted)return;
      setState((){_current=local??song;_local=local!=null;});
      unawaited(p.play().catchError((Object e){if(mounted)setState(()=>_error=_message(e));}));
    }catch(e){
      try{await p.stop();}catch(_){}
      if(mounted)setState((){_current=null;_error=_message(e);});
    }finally{if(mounted)setState(()=>_opening=false);}
  }
  List<Map<String,dynamic>> _filtered(List<Map<String,dynamic>> source){
    bool has(String value,String query)=>query.trim().isEmpty||value.toLowerCase().contains(query.trim().toLowerCase());
    return source.where((x)=>has('${x['title']??''}',_filterTitle)&&
      has('${x['artist']??''}',_filterArtist)&&has('${x['album']??''}',_filterAlbum)).toList();
  }
  Future<void> _shufflePlay()async{
    final source=_filtered(_tab==1?_downloads:_songs);
    if(source.isEmpty)return;
    setState(()=>_shuffle=true);
    await p.setShuffleModeEnabled(true);
    await _openTrack(source[DateTime.now().microsecondsSinceEpoch%source.length],offline:_tab==1);
  }
  Future<void> _showNowPlaying()async{
    if(!mounted||_current==null)return;
    await Navigator.of(context).push<void>(MaterialPageRoute(builder:(_)=>_MusicNowPlayingPage(
      player:p,song:_current!,cover:(size)=>_cover(_current!,size:size),
      onShuffle:(value)async{await p.setShuffleModeEnabled(value);if(mounted)setState(()=>_shuffle=value);},
      onRepeat:(mode)async{await p.setLoopMode(mode);if(mounted)setState(()=>_repeatMode=mode);},
      shuffle:_shuffle,repeatMode:_repeatMode,
    )));
  }
  Future<void> _openTrack(Map<String,dynamic> song,{required bool offline})async{
    await _play(song,offline:offline);
    if(!mounted||_current==null)return;
    await _showNowPlaying();
  }
  Future<void> _showFilters()async{
    final title=TextEditingController(text:_filterTitle);
    final artist=TextEditingController(text:_filterArtist);
    final album=TextEditingController(text:_filterAlbum);
    await showModalBottomSheet<void>(context:context,isScrollControlled:true,
      backgroundColor:const Color(0xFF1A1722),shape:const RoundedRectangleBorder(
        borderRadius:BorderRadius.vertical(top:Radius.circular(25))),
      builder:(ctx)=>Padding(padding:EdgeInsets.fromLTRB(20,20,20,20+MediaQuery.of(ctx).viewInsets.bottom),
        child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[
          Row(children:[const Expanded(child:Text('Filter music',style:TextStyle(color:Colors.white,fontSize:20,fontWeight:FontWeight.w800))),
            IconButton(onPressed:()=>Navigator.pop(ctx),icon:const Icon(Icons.close,color:Colors.white70))]),
          const SizedBox(height:12),
          for(final field in [('Title',title,Icons.music_note),('Artist',artist,Icons.person_outline),('Album',album,Icons.album_outlined)])
            Padding(padding:const EdgeInsets.only(bottom:12),child:TextField(controller:field.$2,
              style:const TextStyle(color:Colors.white),decoration:InputDecoration(
                labelText:field.$1,labelStyle:const TextStyle(color:Colors.white60),
                prefixIcon:Icon(field.$3,color:const Color(0xFFBDA6FF)),
                filled:true,fillColor:const Color(0xFF292432),
                border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide.none)))),
          Row(children:[
            TextButton(onPressed:(){title.clear();artist.clear();album.clear();},child:const Text('Clear')),
            const Spacer(),
            FilledButton(onPressed:(){
              setState((){_filterTitle=title.text;_filterArtist=artist.text;_filterAlbum=album.text;});
              Navigator.pop(ctx);
            },child:const Text('Apply filters')),
          ]),
        ])));
    title.dispose();artist.dispose();album.dispose();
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
    final duration=_num(_media?['duration']);
    final position=_num(_media?['position']).clamp(0.0,_num(_media?['duration'])).toDouble();
    final offline=_tab==1;
    final rawItems=offline?_downloads:(_groupList?_groups:_songs);
    final items=_groupList?rawItems:_filtered(rawItems);
    final bytes=_downloads.fold<int>(0,(sum,x)=>sum+(x['bytes'] as int));
    final titles=['Your library','Offline music','PC connection'];
    return Scaffold(
      backgroundColor: const Color(0xFF080A12),
      appBar: AppBar(
        backgroundColor: const Color(0xFF080A12),
        surfaceTintColor: Colors.transparent,
        titleSpacing:20,
        title:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          const Text('Z  /  AUDIO',style:TextStyle(fontSize:10,fontWeight:FontWeight.w900,letterSpacing:2.8,color:Color(0xFF83E7D3))),
          Text(titles[_tab],style:const TextStyle(fontSize:23,fontWeight:FontWeight.w800,color:Colors.white,letterSpacing:-.5)),
        ]),
        actions:[
          if(api!=null)IconButton(tooltip:'YouTube watchers',icon:const Icon(Icons.subscriptions_outlined),
            onPressed:()=>Navigator.of(context).push(MaterialPageRoute<void>(builder:(_)=>RemoteWatchersScreen(client:api!)))),
          IconButton(tooltip:'Refresh',onPressed:_busy||_opening||_bulk?null:(){
            unawaited(_refreshCache());unawaited(_load(reset:true));
          },icon:const Icon(Icons.refresh_rounded)),
          const SizedBox(width:6),
        ],
      ),
      body:Container(decoration:const BoxDecoration(gradient:LinearGradient(begin:Alignment.topCenter,end:Alignment.bottomCenter,colors:[Color(0xFF101B28),Color(0xFF090D16),Color(0xFF080A12)],stops:[0,.34,1])),child:CustomScrollView(controller:_scroll,slivers:[
        SliverPadding(padding:const EdgeInsets.fromLTRB(18,8,18,12),sliver:SliverList.list(children:[
          if(_tab!=2)...[
            Container(
              padding:const EdgeInsets.all(18),
              decoration:BoxDecoration(
                gradient:const LinearGradient(begin:Alignment.topLeft,end:Alignment.bottomRight,
                  colors:[Color(0xFF164B50),Color(0xFF172A38),Color(0xFF151B29)]),
                borderRadius:BorderRadius.circular(24),
                border:Border.all(color:const Color(0xFF4F9C98).withValues(alpha:.42)),
              ),
              child:Row(children:[
                Container(width:52,height:52,decoration:BoxDecoration(
                  color:const Color(0xFF83E7D3).withValues(alpha:.13),borderRadius:BorderRadius.circular(17)),
                  child:Icon(offline?Icons.offline_pin_rounded:Icons.graphic_eq_rounded,color:const Color(0xFF83E7D3),size:27)),
                const SizedBox(width:14),
                Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
                  Text(offline?'READY WITHOUT WI-FI':'YOUR MUSIC SPACE',style:const TextStyle(
                    color:Color(0xFF9CEBDD),fontSize:10,fontWeight:FontWeight.w800,letterSpacing:1.4)),
                  const SizedBox(height:5),
                  Text(offline?'${_downloads.length} tracks downloaded':'${_total??_songs.length} tracks in your collection',
                    style:const TextStyle(color:Colors.white,fontSize:17,fontWeight:FontWeight.w800)),
                  const SizedBox(height:3),
                  Text(offline?'${(bytes/(1024*1024)).toStringAsFixed(1)} MiB stored on this phone':
                    api==null?'Pair a PC from Mobile Link to browse music':_stream?'Connected to your PC music library':'PC library currently unavailable',
                    style:const TextStyle(color:Colors.white60,fontSize:12)),
                ])),
              ]),
            ),
            const SizedBox(height:18),
          ],
          if(_current!=null&&_tab!=2) _nowPlayingCard(),
          if(_tab==2)Container(
            padding:const EdgeInsets.all(18),
            decoration:BoxDecoration(color:const Color(0xFF191720),borderRadius:BorderRadius.circular(22),
              border:Border.all(color:const Color(0xFF35303F))),
            child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
              const Text('DESKTOP PLAYER',style:TextStyle(color:Color(0xFFC4AEFF),fontSize:11,fontWeight:FontWeight.w800,letterSpacing:1.4)),
              const SizedBox(height:12),
              Text('${_media?['title']??'No shared playback status'}',
                style:const TextStyle(color:Colors.white,fontSize:18,fontWeight:FontWeight.w700)),
              if(duration>0)Slider(value:position,max:duration,activeColor:const Color(0xFFB59AFF),
                onChanged:_control&&!_opening?(v){}:null,onChangeEnd:_control&&!_opening?(v)=>_command('seek',value:v):null),
              Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[
                Text(_clock(position),style:const TextStyle(color:Colors.white60,fontSize:11)),
                Text(_clock(duration),style:const TextStyle(color:Colors.white60,fontSize:11)),
              ]),
              Row(mainAxisAlignment:MainAxisAlignment.center,children:[
                for(final action in ['previous','play','pause','next'])IconButton(
                  onPressed:_control&&!_opening?()=>_command(action):null,
                  icon:Icon({'previous':Icons.skip_previous_rounded,'play':Icons.play_arrow_rounded,
                    'pause':Icons.pause_rounded,'next':Icons.skip_next_rounded}[action],
                    color:const Color(0xFFC5AEFF),size:28)),
              ]),
            ]),
          ),
          if(!offline&&_stream)...[
            Row(children:[
              const Expanded(child:Text('BROWSE MUSIC',style:TextStyle(color:Colors.white,fontSize:14,fontWeight:FontWeight.w800,letterSpacing:1))),
              IconButton(tooltip:'Filter by title, artist, or album',onPressed:_showFilters,icon:const Icon(Icons.tune_rounded,color:Color(0xFF83E7D3))),
              if(_total!=null)Text('$_total tracks',style:const TextStyle(color:Colors.white54,fontSize:12)),
            ]),
            const SizedBox(height:10),
            if(!_playlistView)TextField(controller:_search,maxLength:200,enabled:!_busy&&!_bulk,
              buildCounter:(context,{required currentLength,required isFocused,required maxLength})=>null,
              textInputAction:TextInputAction.search,onSubmitted:(_)=>_load(reset:true),
              style:const TextStyle(color:Colors.white),
              decoration:InputDecoration(hintText:'Search songs, artists, albums',
                hintStyle:const TextStyle(color:Colors.white38),prefixIcon:const Icon(Icons.search_rounded,color:Color(0xFF83E7D3)),
                suffixIcon:IconButton(onPressed:_busy||_bulk?null:()=>_load(reset:true),icon:const Icon(Icons.arrow_forward_rounded)),
                filled:true,fillColor:const Color(0xFF15212C),border:OutlineInputBorder(borderRadius:BorderRadius.circular(16),borderSide:BorderSide.none))),
            const SizedBox(height:10),
            if(_browse||_playlists)SingleChildScrollView(scrollDirection:Axis.horizontal,child:Row(children:[
              for(final v in ['songs',if(_browse)...['artists','albums','folders'],if(_playlists)'playlists'])
                Padding(padding:const EdgeInsets.only(right:7),child:ChoiceChip(
                  label:Text(v[0].toUpperCase()+v.substring(1)),selected:_view==v,
                  selectedColor:const Color(0xFF245B5A),backgroundColor:const Color(0xFF17232E),
                  labelStyle:TextStyle(color:_view==v?Colors.white:Colors.white70),
                  onSelected:_busy||_opening||_bulk?null:(_)=>_browseTo(v))),
            ])),
            if(_group!=null)Align(alignment:Alignment.centerLeft,child:TextButton.icon(
              onPressed:_busy||_bulk?null:()=>_browseTo(_view),icon:const Icon(Icons.arrow_back_rounded),
              label:Text(_playlistView?(_playlist?['name'] as String? ?? 'Playlist'):_group!))),
            if(_playlistView&&_group==null&&_playlistEdit)Align(alignment:Alignment.centerLeft,child:TextButton.icon(
              onPressed:_busy||_opening||_downloading?null:_createPlaylist,icon:const Icon(Icons.add),label:const Text('New playlist'))),
            if(!_groupList&&!_playlistView)DropdownButton<String>(value:_sort,isExpanded:true,
              dropdownColor:const Color(0xFF211E29),style:const TextStyle(color:Colors.white),
              items:const [DropdownMenuItem(value:'title',child:Text('Title A–Z')),
                DropdownMenuItem(value:'title_desc',child:Text('Title Z–A')),
                DropdownMenuItem(value:'artist',child:Text('Artist')),
                DropdownMenuItem(value:'album',child:Text('Album')),
                DropdownMenuItem(value:'duration',child:Text('Longest first'))],
              onChanged:_busy||_opening||_bulk?null:(v){if(v!=null){setState(()=>_sort=v);_load(reset:true);}}),
            const SizedBox(height:8),
            Row(children:[
              Expanded(child:FilledButton.icon(
                style:FilledButton.styleFrom(backgroundColor:const Color(0xFF287F78),foregroundColor:Colors.white,
                  minimumSize:const Size.fromHeight(50),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(15))),
                onPressed:_opening||_busy||_filtered(_tab==1?_downloads:_songs).isEmpty?null:_shufflePlay,
                icon:const Icon(Icons.shuffle_rounded),label:const Text('Shuffle play'))),
              const SizedBox(width:9),
              Expanded(child:OutlinedButton.icon(
                style:OutlinedButton.styleFrom(foregroundColor:const Color(0xFF9CEBDD),
                  minimumSize:const Size.fromHeight(50),side:const BorderSide(color:Color(0xFF69518A)),
                  shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(15))),
                onPressed:_opening||_busy||_filtered(_tab==1?_downloads:_songs).isEmpty
                  ?null:()=>_openTrack(_filtered(_tab==1?_downloads:_songs).first,offline:_tab==1),
                icon:const Icon(Icons.play_arrow_rounded),label:const Text('Play all'))),
            ]),
            const SizedBox(height:9),
            FilledButton.tonalIcon(
              style:FilledButton.styleFrom(foregroundColor:Colors.white,backgroundColor:const Color(0xFF292334),
                minimumSize:const Size.fromHeight(46),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(15))),
              onPressed:_downloading||_busy||_opening?null:()=>_downloadMatching(entireLibrary:true),
              icon:const Icon(Icons.download_for_offline_rounded),label:const Text('Download entire library')),
            Align(alignment:Alignment.center,child:TextButton.icon(
              onPressed:_downloading||_busy||_opening||!_stream?null:()=>_downloadMatching(),
              icon:const Icon(Icons.filter_alt_outlined,size:18),label:const Text('Download current selection'))),
          ],
          if(_error!=null)Container(margin:const EdgeInsets.only(top:12),padding:const EdgeInsets.all(12),
            decoration:BoxDecoration(color:const Color(0xFF4A2028),borderRadius:BorderRadius.circular(12)),
            child:Text(_error!,style:const TextStyle(color:Color(0xFFFFC2C8)))),
          if(_downloading)...[
            const SizedBox(height:12),
            Text(_bulk?'Library download · $_batchDone / $_batchTotal processed':'Saving current track · ${(_progress*100).round()}%',
              style:const TextStyle(color:Colors.white70,fontWeight:FontWeight.w600)),
            const SizedBox(height:7),
            ClipRRect(borderRadius:BorderRadius.circular(20),child:LinearProgressIndicator(value:_progress,
              minHeight:7,backgroundColor:const Color(0xFF34303D),color:const Color(0xFF83E7D3))),
            Align(alignment:Alignment.centerRight,child:TextButton(onPressed:(){_cancel=true;},
              child:const Text('Cancel download',style:TextStyle(color:Color(0xFFFFB8C0))))),
          ],
          if(offline)...[
            Row(children:[
              const Expanded(child:Text('SAVED ON THIS DEVICE',style:TextStyle(color:Colors.white,fontSize:13,fontWeight:FontWeight.w800,letterSpacing:1))),
              Text('${items.length} shown',style:const TextStyle(color:Colors.white54,fontSize:12)),
              IconButton(tooltip:'Filter downloads',onPressed:_showFilters,icon:const Icon(Icons.tune_rounded,color:Color(0xFF83E7D3))),
            ]),
            const SizedBox(height:10),
            Row(children:[
              Expanded(child:FilledButton.icon(
                style:FilledButton.styleFrom(backgroundColor:const Color(0xFF287F78),foregroundColor:Colors.white),
                onPressed:items.isEmpty?null:()=>_shufflePlay(),
                icon:const Icon(Icons.shuffle_rounded),label:const Text('Shuffle downloads'))),
              const SizedBox(width:8),
              Expanded(child:OutlinedButton.icon(
                style:OutlinedButton.styleFrom(foregroundColor:const Color(0xFF9CEBDD)),
                onPressed:items.isEmpty?null:()=>_openTrack(items.first,offline:true),
                icon:const Icon(Icons.play_arrow_rounded),label:const Text('Play downloads'))),
            ]),
          ],
          if(_tab==2&&_media==null)const Padding(padding:EdgeInsets.all(16),child:Text('Connect to a paired PC to control desktop playback.',style:TextStyle(color:Colors.white60))),
        ])),
        SliverPadding(padding:const EdgeInsets.fromLTRB(14,0,14,112),sliver:SliverList(
          delegate:SliverChildBuilderDelegate((context,index){
            final song=items[index];
            if(_groupList)return Container(
              margin:const EdgeInsets.only(bottom:9),decoration:BoxDecoration(color:const Color(0xFF191720),
                borderRadius:BorderRadius.circular(17),border:Border.all(color:const Color(0xFF263A46))),
              child:ListTile(contentPadding:const EdgeInsets.symmetric(horizontal:14,vertical:5),
                leading:Container(width:48,height:48,decoration:BoxDecoration(color:const Color(0xFF302447),borderRadius:BorderRadius.circular(14)),
                  child:const Icon(Icons.folder_rounded,color:Color(0xFFC5AEFF))),
                title:Text('${song['name']}',style:const TextStyle(color:Colors.white,fontWeight:FontWeight.w700)),
                subtitle:Text('${song['count']} tracks',style:const TextStyle(color:Colors.white54)),
                trailing:_playlistView&&_playlistEdit?PopupMenuButton<String>(enabled:!_busy&&!_opening&&!_downloading,
                  onSelected:(action)=>_playlistAction(action,song),itemBuilder:(_)=>const [
                    PopupMenuItem(value:'rename',child:Text('Rename')),PopupMenuItem(value:'delete',child:Text('Delete playlist'))])
                  :const Icon(Icons.chevron_right,color:Colors.white54),
                onTap:_busy||_bulk?null:()=>_browseTo(_view,group:song[_playlistView?'id':'name'] as String)));
            return Container(
              margin:const EdgeInsets.only(bottom:9),decoration:BoxDecoration(
                color:const Color(0xFF151F2B),borderRadius:BorderRadius.circular(18),
                border:Border.all(color:const Color(0xFF263A46))),
              child:ListTile(contentPadding:const EdgeInsets.fromLTRB(10,7,8,7),
                leading:ClipRRect(borderRadius:BorderRadius.circular(12),child:SizedBox(
                  width:58,height:58,child:_cover(song,size:58))),
                title:Text('${song['title']??'Track'}',maxLines:1,overflow:TextOverflow.ellipsis,
                  style:const TextStyle(color:Colors.white,fontWeight:FontWeight.w700,fontSize:14)),
                subtitle:Padding(padding:const EdgeInsets.only(top:4),child:Text(
                  '${song['artist']??'Unknown artist'} · ${song['album']??'Unknown album'}${song['legacyId'] is int?' · Previous download':''}',
                  maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Colors.white54,fontSize:11))),
                enabled:!_opening&&!_busy&&(_tab!=2||_control),onTap:()=>_openTrack(song,offline:offline),
                trailing:offline?IconButton(tooltip:'Remove download',onPressed:_downloading?null:()=>_remove(song),
                  icon:const Icon(Icons.delete_outline_rounded,color:Colors.white54)):
                  _playlistEdit?_trackActions(song):_saved(song)!=null
                    ?const Icon(Icons.check_circle_rounded,color:Color(0xFFB89AFF))
                    :IconButton(tooltip:'Save for offline playback',onPressed:_stream&&!_downloading?()=>_download(song):null,
                      icon:const Icon(Icons.download_rounded,color:Color(0xFF83E7D3))),
              ));
          },childCount:items.length))),
        SliverPadding(padding:const EdgeInsets.fromLTRB(18,0,18,112),sliver:SliverList.list(children:[
          if(!offline&&_more)OutlinedButton(onPressed:_busy||_bulk?null:()=>_load(reset:false),child:const Text('Load more')),
          if(items.isEmpty&&!_busy)Padding(padding:const EdgeInsets.symmetric(vertical:35),child:Column(children:[
            Icon(offline?Icons.download_for_offline_outlined:Icons.music_off_rounded,size:42,color:Colors.white30),
            const SizedBox(height:10),
            Text(offline?'No offline music yet':'No tracks available',
              style:const TextStyle(color:Colors.white,fontWeight:FontWeight.w700,fontSize:16)),
            const SizedBox(height:5),
            Text(offline?'Save tracks from your library to play them anywhere.':'Open Media Center on your PC, then refresh the library.',
              textAlign:TextAlign.center,style:const TextStyle(color:Colors.white54,fontSize:12)),
          ])),
          if(_busy||_opening)const Padding(padding:EdgeInsets.all(22),child:Center(child:CircularProgressIndicator(color:Color(0xFF83E7D3)))),
          const SizedBox(height:10),
          const Text('Offline tracks are stored on this phone with their artwork and metadata. Saved music plays without a PC connection or Tailscale.',
            textAlign:TextAlign.center,style:TextStyle(color:Colors.white38,fontSize:11,height:1.5)),
        ])),
      ])),
      bottomNavigationBar:Container(
        decoration:const BoxDecoration(color:Color(0xFF0D1721),border:Border(top:BorderSide(color:Color(0xFF263A46)))),
        child:Column(mainAxisSize:MainAxisSize.min,children:[
          if(_current!=null&&_tab!=2)Container(
            margin:const EdgeInsets.fromLTRB(12,8,12,5),
            padding:const EdgeInsets.symmetric(horizontal:10,vertical:7),
            decoration:BoxDecoration(color:const Color(0xFF1A3038),borderRadius:BorderRadius.circular(17),
              border:Border.all(color:const Color(0xFF386C6C))),
            child:Material(color:Colors.transparent,child:InkWell(
              borderRadius:BorderRadius.circular(15),onTap:_showNowPlaying,
              child:Row(children:[
              ClipRRect(borderRadius:BorderRadius.circular(8),child:SizedBox(width:38,height:38,child:_cover(_current!,size:38))),
              const SizedBox(width:10),
              Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,mainAxisSize:MainAxisSize.min,children:[
                Text('${_current!['title']}',maxLines:1,overflow:TextOverflow.ellipsis,
                  style:const TextStyle(color:Colors.white,fontSize:12,fontWeight:FontWeight.w700)),
                Text('${_current!['artist']??'Unknown artist'}',maxLines:1,overflow:TextOverflow.ellipsis,
                  style:const TextStyle(color:Colors.white54,fontSize:10)),
              ])),
              StreamBuilder<bool>(stream:p.playingStream,builder:(context,snapshot)=>IconButton(
                visualDensity:VisualDensity.compact,
                onPressed:()=>snapshot.data==true?unawaited(p.pause()):unawaited(p.play().catchError((Object _){})),
                icon:Icon(snapshot.data==true?Icons.pause_rounded:Icons.play_arrow_rounded,color:const Color(0xFF83E7D3),size:27))),
            ]))),
          ),
          NavigationBar(
            backgroundColor:const Color(0xFF0D1721),surfaceTintColor:Colors.transparent,
            indicatorColor:const Color(0xFF245B5A),height:68,
            selectedIndex:_tab,
            onDestinationSelected:_opening||_busy||_bulk?null:(v)async{
              if(v==2){await p.stop();if(!mounted)return;}
              setState(()=>_tab=v);
              if(v==0)unawaited(_load(reset:true));
            },
            destinations:const[
              NavigationDestination(icon:Icon(Icons.library_music_outlined),selectedIcon:Icon(Icons.library_music),label:'Library'),
              NavigationDestination(icon:Icon(Icons.download_for_offline_outlined),selectedIcon:Icon(Icons.download_for_offline),label:'Downloads'),
              NavigationDestination(icon:Icon(Icons.computer_outlined),selectedIcon:Icon(Icons.computer),label:'PC'),
            ],
          ),
        ]),
      ),
    );
  }

  Widget _nowPlayingCard(){
    final song=_current!;
    return Container(
      margin:const EdgeInsets.only(bottom:22),
      padding:const EdgeInsets.all(15),
      decoration:BoxDecoration(
        gradient:const LinearGradient(begin:Alignment.topLeft,end:Alignment.bottomRight,
          colors:[Color(0xFF174A4C),Color(0xFF1A2938),Color(0xFF151B29)]),
        borderRadius:BorderRadius.circular(24),border:Border.all(color:const Color(0xFF5DABA0).withValues(alpha:.5))),
      child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Row(children:[
          const Icon(Icons.equalizer_rounded,color:Color(0xFFC5AEFF),size:18),
          const SizedBox(width:7),
          const Text('NOW PLAYING',style:TextStyle(color:Color(0xFFCBB8FF),fontSize:10,fontWeight:FontWeight.w800,letterSpacing:1.5)),
          const Spacer(),
          if(_local)const Chip(avatar:Icon(Icons.offline_bolt_rounded,size:14),label:Text('OFFLINE')),
        ]),
        const SizedBox(height:14),
        Row(children:[
          ClipRRect(borderRadius:BorderRadius.circular(15),child:SizedBox(width:82,height:82,child:_cover(song,size:82))),
          const SizedBox(width:13),
          Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text('${song['title']}',maxLines:2,overflow:TextOverflow.ellipsis,
              style:const TextStyle(color:Colors.white,fontWeight:FontWeight.w800,fontSize:16)),
            const SizedBox(height:5),
            Text('${song['artist']??'Unknown artist'}',maxLines:1,overflow:TextOverflow.ellipsis,
              style:const TextStyle(color:Colors.white70,fontSize:12)),
            const SizedBox(height:3),
            Text('${song['album']??'Unknown album'}',maxLines:1,overflow:TextOverflow.ellipsis,
              style:const TextStyle(color:Colors.white38,fontSize:11)),
          ])),
        ]),
        const SizedBox(height:10),
        StreamBuilder<Duration>(stream:p.positionStream,builder:(context,snapshot){
          final max=(p.duration?.inMilliseconds??0).toDouble();
          final pos=(snapshot.data?.inMilliseconds??0).toDouble();
          return Column(children:[
            if(max>0)Slider(value:pos.clamp(0.0,max).toDouble(),max:max,
              activeColor:const Color(0xFFC1A8FF),inactiveColor:Colors.white12,
              onChanged:_opening?null:(v)=>unawaited(p.seek(Duration(milliseconds:v.round())).catchError((Object _){}))),
            Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[
              Text(_clock(pos/1000),style:const TextStyle(color:Colors.white54,fontSize:10)),
              Text(_clock(max/1000),style:const TextStyle(color:Colors.white54,fontSize:10)),
            ]),
          ]);
        }),
        const SizedBox(height:2),
        Row(mainAxisAlignment:MainAxisAlignment.center,children:[
          IconButton(onPressed:_opening?null:()=>unawaited(p.seek(Duration.zero)),icon:const Icon(Icons.skip_previous_rounded,color:Colors.white70)),
          StreamBuilder<bool>(stream:p.playingStream,builder:(context,snapshot)=>IconButton(
            onPressed:_opening?null:(){
              if(snapshot.data==true){unawaited(p.pause());}
              else{unawaited(p.play().catchError((Object e){if(mounted)setState(()=>_error=_message(e));}));}
            },
            icon:Container(width:48,height:48,decoration:const BoxDecoration(color:Color(0xFF83E7D3),shape:BoxShape.circle),
              child:Icon(snapshot.data==true?Icons.pause_rounded:Icons.play_arrow_rounded,color:Color(0xFF10252B),size:29)))),
          IconButton(onPressed:_opening?null:()=>unawaited(p.seek(p.position+const Duration(seconds:15))),
            icon:const Icon(Icons.skip_next_rounded,color:Colors.white70)),
        ]),
        Center(child:Text(_local?'Playing from this phone':'Streaming from your PC',
          style:const TextStyle(color:Colors.white38,fontSize:10))),
      ]),
    );
  }

}
class _MusicNowPlayingPage extends StatefulWidget{
  const _MusicNowPlayingPage({required this.player,required this.song,required this.cover,
    required this.onShuffle,required this.onRepeat,required this.shuffle,required this.repeatMode});
  final AudioPlayer player;
  final Map<String,dynamic> song;
  final Widget Function(double size) cover;
  final Future<void> Function(bool value) onShuffle;
  final Future<void> Function(LoopMode mode) onRepeat;
  final bool shuffle;
  final LoopMode repeatMode;
  @override
  State<_MusicNowPlayingPage> createState()=>_MusicNowPlayingPageState();
}
class _MusicNowPlayingPageState extends State<_MusicNowPlayingPage>{
  bool _shuffle=false;
  LoopMode _repeat=LoopMode.off;
  @override
  void initState(){super.initState();_shuffle=widget.shuffle;_repeat=widget.repeatMode;}
  String _time(Duration d)=>'${d.inMinutes}:${(d.inSeconds%60).toString().padLeft(2,'0')}';
  @override
  Widget build(BuildContext context){
    final p=widget.player;
    return Scaffold(
      backgroundColor:const Color(0xFF080A12),
      appBar:AppBar(backgroundColor:const Color(0xFF080A12),foregroundColor:Colors.white,
        title:const Text('NOW PLAYING',style:TextStyle(fontSize:12,letterSpacing:2,fontWeight:FontWeight.w800)),centerTitle:true),
      body:Container(decoration:const BoxDecoration(gradient:LinearGradient(begin:Alignment.topCenter,end:Alignment.bottomCenter,colors:[Color(0xFF174347),Color(0xFF101B28),Color(0xFF080A12)],stops:[0,.42,1])),child:SafeArea(child:LayoutBuilder(builder:(context,constraints){
        final coverSize=(constraints.maxWidth-40).clamp(120.0,340.0).toDouble().clamp(1.0,constraints.maxHeight*.38).toDouble();
        return SingleChildScrollView(padding:const EdgeInsets.fromLTRB(20,8,20,18),child:ConstrainedBox(
          constraints:BoxConstraints(minHeight:constraints.maxHeight),child:Column(mainAxisSize:MainAxisSize.min,children:[
            Center(child:Container(width:coverSize,height:coverSize,constraints:BoxConstraints(maxHeight:constraints.maxHeight*.38),
              decoration:BoxDecoration(borderRadius:BorderRadius.circular(24),boxShadow:[BoxShadow(
                color:const Color(0xFF65D6C2).withValues(alpha:.2),blurRadius:35,spreadRadius:2)]),
              child:ClipRRect(borderRadius:BorderRadius.circular(24),child:widget.cover(coverSize)))),
            const SizedBox(height:20),
            StreamBuilder<SequenceState?>(stream:p.sequenceStateStream,builder:(context,snapshot){
              final tag=snapshot.data?.currentSource?.tag;
              final title=tag is MediaItem?tag.title:'${widget.song['title']??'Track'}';
              final artist=tag is MediaItem?(tag.artist??''):'${widget.song['artist']??'Unknown artist'}';
              final album=tag is MediaItem?(tag.album??''):'${widget.song['album']??''}';
              return Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
                Align(alignment:Alignment.centerLeft,child:Text(title,maxLines:2,overflow:TextOverflow.ellipsis,
                  style:const TextStyle(color:Colors.white,fontSize:22,fontWeight:FontWeight.w800))),
                const SizedBox(height:6),Align(alignment:Alignment.centerLeft,child:Text('$artist${album.isEmpty?'':' · $album'}',
                  maxLines:2,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Colors.white60,fontSize:13))),
              ]);
            }),
            const SizedBox(height:16),
            StreamBuilder<Duration>(stream:p.positionStream,builder:(context,snapshot){
              final duration=p.duration??Duration.zero;final position=snapshot.data??Duration.zero;
              final max=duration.inMilliseconds.toDouble();final value=position.inMilliseconds.toDouble().clamp(0.0,max>0?max:1.0);
              return Column(children:[
                Slider(value:value,max:max>0?max:1,activeColor:const Color(0xFFC0A6FF),inactiveColor:Colors.white12,
                  onChanged:max<=0?null:(v)=>unawaited(p.seek(Duration(milliseconds:v.round())))),
                Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[
                  Text(_time(position),style:const TextStyle(color:Colors.white54,fontSize:11)),
                  Text(_time(duration),style:const TextStyle(color:Colors.white54,fontSize:11)),
                ]),
              ]);
            }),
            const SizedBox(height:4),
            Row(mainAxisAlignment:MainAxisAlignment.spaceEvenly,children:[
              IconButton(tooltip:'Previous',onPressed:()=>unawaited((p.hasPrevious?p.seekToPrevious():p.seek(Duration.zero))),
                icon:const Icon(Icons.skip_previous_rounded,color:Colors.white,size:32)),
              StreamBuilder<bool>(stream:p.playingStream,builder:(context,snapshot)=>IconButton(
                tooltip:snapshot.data==true?'Pause':'Play',onPressed:()=>unawaited(snapshot.data==true?p.pause():p.play()),
                icon:Container(width:62,height:62,decoration:const BoxDecoration(color:Color(0xFF83E7D3),shape:BoxShape.circle),
                  child:Icon(snapshot.data==true?Icons.pause_rounded:Icons.play_arrow_rounded,color:Color(0xFF10252B),size:36)))),
              IconButton(tooltip:'Next',onPressed:p.hasNext?()=>unawaited(p.seekToNext()):null,
                icon:const Icon(Icons.skip_next_rounded,color:Colors.white,size:32)),
            ]),
            const SizedBox(height:8),
            Wrap(alignment:WrapAlignment.center,spacing:16,runSpacing:4,children:[
              _ModeButton(icon:Icons.shuffle_rounded,label:'Shuffle',active:_shuffle,onTap:()async{
                final next=!_shuffle;setState(()=>_shuffle=next);await widget.onShuffle(next);
              }),
              _ModeButton(icon:_repeat==LoopMode.one?Icons.repeat_one_rounded:Icons.repeat_rounded,
                label:_repeat==LoopMode.off?'Repeat off':_repeat==LoopMode.one?'Repeat one':'Repeat all',
                active:_repeat!=LoopMode.off,onTap:()async{
                  final next=_repeat==LoopMode.off?LoopMode.all:_repeat==LoopMode.all?LoopMode.one:LoopMode.off;
                  setState(()=>_repeat=next);await widget.onRepeat(next);
                }),
            ]),
            const SizedBox(height:12),
            const Text('Z MUSIC',style:TextStyle(color:Color(0xFF806DA2),fontSize:10,fontWeight:FontWeight.w800,letterSpacing:2)),
          ])));
      }))),
    );
  }
}
class _ModeButton extends StatelessWidget{
  const _ModeButton({required this.icon,required this.label,required this.active,required this.onTap});
  final IconData icon;final String label;final bool active;final VoidCallback onTap;
  @override
  Widget build(BuildContext context)=>TextButton.icon(onPressed:onTap,
    icon:Icon(icon,color:active?const Color(0xFF83E7D3):Colors.white54),
    label:Text(label,style:TextStyle(color:active?const Color(0xFF83E7D3):Colors.white54)));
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
