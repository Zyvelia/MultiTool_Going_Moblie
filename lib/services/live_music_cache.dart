import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:path_provider/path_provider.dart';
import 'package:just_audio/just_audio.dart';
import 'live_server_client.dart';

const _types=<String,String>{'audio/mpeg':'mp3','audio/mp4':'m4a','audio/aac':'aac',
  'audio/flac':'flac','audio/wav':'wav','audio/ogg':'ogg'};

class _Response {
  _Response(this.client,this.response);
  final HttpClient client;
  final HttpClientResponse response;
  String get type=>response.headers.contentType?.mimeType??'';
  void close()=>client.close(force:true);
  Stream<List<int>> get bytes async*{
    try{yield* response.timeout(const Duration(seconds:20));}finally{close();}
  }
}

Future<_Response> _request(LiveServerClient api,Uri uri,{int? start,int? end})async{
  final client=HttpClient()..findProxy=((_)=>'DIRECT')
    ..connectionTimeout=const Duration(seconds:8)..autoUncompress=false;
  try{
    final req=await client.getUrl(uri).timeout(const Duration(seconds:10));
    req.followRedirects=false;
    api.musicHeaders.forEach((name,value)=>req.headers.set(name,value));
    req.headers.set(HttpHeaders.acceptEncodingHeader,'identity');
    if(start!=null||end!=null){
      final from=start??0;
      if(from<0||(end!=null&&end<=from))throw const FormatException('Invalid range.');
      req.headers.set(HttpHeaders.rangeHeader,'bytes=$from-${end==null?'':end-1}');
    }
    return _Response(client,await req.close().timeout(const Duration(seconds:15)));
  }catch(_){client.close(force:true);rethrow;}
}
void _checkAudio(_Response out,{required bool ranged}){
  if(out.response.statusCode!=(ranged?206:200)){
    throw LiveServerException('Audio HTTP ${out.response.statusCode}. Check sharing permissions and the PC library.');
  }
  if(!_types.containsKey(out.type)||out.response.contentLength<=0){
    throw const LiveServerException('Unsupported or empty audio response.');
  }
}

class LiveRangeAudioSource extends StreamAudioSource {
  LiveRangeAudioSource(this.api,this.id,{super.tag});
  final LiveServerClient api;
  final String id;
  @override
  Future<StreamAudioResponse> request([int? start,int? end])async{
    final out=await _request(api,api.musicUri(id),start:start,end:end);
    try{
      _checkAudio(out,ranged:start!=null||end!=null);
      final res=out.response;
      var offset=0,length=res.contentLength;
      if(res.statusCode==206){
        final m=RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(res.headers.value(HttpHeaders.contentRangeHeader)??'');
        if(m==null)throw const FormatException('Invalid audio range.');
        offset=int.parse(m.group(1)!);
        final last=int.parse(m.group(2)!);
        length=int.parse(m.group(3)!);
        if(offset!=(start??0)||last<offset||last>=length||last-offset+1!=res.contentLength||
            (end!=null&&last>=end))throw const FormatException('Audio range mismatch.');
      }
      return StreamAudioResponse(rangeRequestsSupported:true,sourceLength:length,
        contentLength:res.contentLength,offset:offset,contentType:out.type,stream:out.bytes);
    }catch(_){out.close();rethrow;}
  }
}

Future<Uint8List?> fetchLiveArtwork(LiveServerClient api,String id)async{
  _Response? out;
  try{
    out=await _request(api,api.musicArtworkUri(id));
    final size=out.response.contentLength;
    if(out.response.statusCode!=200||out.type!='image/jpeg'||size<=0||size>512*1024)return null;
    final bytes=BytesBuilder(copy:false);
    await for(final chunk in out.bytes){
      if(chunk.length>size-bytes.length)return null;
      bytes.add(chunk);
    }
    final data=bytes.takeBytes();
    return data.length==size&&data.length>=4&&data[0]==255&&data[1]==216?data:null;
  }catch(_){return null;}finally{out?.close();}
}

class LiveMusicCache {
  static const maxTrack=250*1024*1024,maxCache=5*1024*1024*1024;
  static bool _writing=false;
  static final _key=RegExp(r'^[0-9a-f]{64}$');
  Future<Directory> _root()async{
    final base=await getApplicationSupportDirectory();
    return Directory('${base.path}/mobile_link_music_v1').create(recursive:true);
  }
  Future<List<Map<String,dynamic>>> list()async{
    final dir=await _root();final items=<Map<String,dynamic>>[];
    await for(final entry in dir.list(followLinks:false)){
      if(entry is! File||!entry.path.endsWith('.json'))continue;
      try{
        if(await entry.length()>16384)continue;
        final m=jsonDecode(await entry.readAsString());
        if(m is! Map<String,dynamic>||m['key'] is! String||!_key.hasMatch(m['key'] as String)||
          m['id'] is! String||!LiveServerClient.validTrackId(m['id'] as String)||
          !_types.containsKey(m['mime'])||m['bytes'] is! int||m['bytes']<=0||m['bytes']>maxTrack||
          entry.path!='${dir.path}/${m['key']}.json')continue;
        final audio=File('${dir.path}/${m['key']}.${_types[m['mime']]}');
        if(!await audio.exists()||await audio.length()!=m['bytes'])continue;
        final art=File('${dir.path}/${m['key']}.jpg');
        items.add({...m,'localPath':audio.path,
          if(await art.exists()&&await art.length()<=512*1024)'artPath':art.path});
      }catch(_){}
    }
    items.sort((a,b)=>'${a['title']}'.compareTo('${b['title']}'));
    return items;
  }
  Future<void> remove(Map<String,dynamic> item)async{
    if(_writing)throw const LiveServerException('Wait for the current download.');
    final key=item['key'];if(key is! String||!_key.hasMatch(key)||!_types.containsKey(item['mime']))return;
    final dir=await _root();
    for(final suffix in ['json','jpg',_types[item['mime']]!]){
      final file=File('${dir.path}/$key.$suffix');if(await file.exists())await file.delete();
    }
  }
  Future<void> save(LiveServerClient api,Map<String,dynamic> song,
    {required void Function(double) progress,required bool Function() cancelled})async{
    final id=song['id'] as String,key=api.musicCacheKey(id);
    if(_writing)throw const LiveServerException('Another download is active.');
    _writing=true;
    _Response? out;IOSink? sink;File? part,metaPart,artPart,audio,art;
    bool committed=false;
    try{
      final dir=await _root();
      if((await list()).any((x)=>x['key']==key))return;
      if(cancelled())throw const LiveServerException('Download cancelled.');
      var used=0;
      await for(final entity in dir.list(followLinks:false)){
        if(entity is File){
          if(entity.path.endsWith('.part')){await entity.delete();}
          else{used+=await entity.length();}
        }
      }
      out=await _request(api,api.musicUri(id));
      _checkAudio(out,ranged:false);
      final size=out.response.contentLength,mime=out.type;
      if(size>maxTrack||size>maxCache-used-540672){
        throw const LiveServerException('Track exceeds 250 MiB or the 5 GiB cache is full.');
      }
      final ext=_types[mime]!;
      part=File('${dir.path}/$key.$ext.part');
      metaPart=File('${dir.path}/$key.json.part');
      artPart=File('${dir.path}/$key.jpg.part');
      audio=File('${dir.path}/$key.$ext');
      art=File('${dir.path}/$key.jpg');
      sink=part.openWrite();
      var received=0;
      await for(final chunk in out.bytes){
        if(cancelled())throw const LiveServerException('Download cancelled.');
        if(chunk.length>size-received)throw const FormatException('Unexpected audio size.');
        sink.add(chunk);received+=chunk.length;await sink.flush();progress(received/size);
      }
      await sink.close();sink=null;
      if(cancelled()||received!=size||await part.length()!=size)throw const LiveServerException('Incomplete or cancelled download.');
      final cover=await fetchLiveArtwork(api,id);
      if(cancelled())throw const LiveServerException('Download cancelled.');
      if(cover!=null)await artPart.writeAsBytes(cover,flush:true);
      String clean(Object? v){final s='${v??''}';return s.length>300?s.substring(0,300):s;}
      final duration=song['duration'];
      await metaPart.writeAsString(jsonEncode({'key':key,'id':id,'title':clean(song['title']),
        'artist':clean(song['artist']),'album':clean(song['album']),
        'duration':duration is num&&duration.isFinite?duration:0,'mime':mime,'bytes':size}),flush:true);
      await part.rename(audio.path);
      if(cover!=null)await artPart.rename(art.path);
      await metaPart.rename('${dir.path}/$key.json');
      committed=true;
    }finally{
      out?.close();
      try{await sink?.close();}catch(_){}
      for(final file in [part,metaPart,artPart,if(!committed)audio,if(!committed)art]){
        try{if(file!=null&&await file.exists())await file.delete();}catch(_){}
      }
      _writing=false;
    }
  }
}
