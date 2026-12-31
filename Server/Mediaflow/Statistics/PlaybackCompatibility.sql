WITH reports AS (
  SELECT DISTINCT s.root id,s.client,s.device_type,d.client_version,e.video,e.audio,e.audio_index,d.source_height,d.source_channels,e.method
  FROM mf_pa_sessions s JOIN mf_events e ON e.session=s.id LEFT JOIN mf_playback_details d ON d.event=e.id
  WHERE e.id NOT IN mf_history_conflicts AND e.kind IN ('start','progress') AND ((e.stamp >= $from AND e.stamp < $until)
       OR EXISTS(SELECT 1 FROM mf_pa_active a WHERE a.event=e.id))
), classified AS (
  SELECT id,client,device_type,client_version,video,audio,audio_index,source_height,source_channels,
    CASE WHEN max(method='Transcode')=1 THEN 'Transcode' WHEN max(method='DirectStream')=1 THEN 'DirectStream'
         WHEN count(method)=count(*) AND min(method='DirectPlay')=1 THEN 'DirectPlay' ELSE 'unknown' END mode
  FROM reports GROUP BY id,client,device_type,client_version,video,audio,audio_index,source_height,source_channels
)
SELECT client,client_version clientVersion,device_type platform,video sourceVideoCodec,audio selectedAudioCodec,
       audio_index selectedAudioIndex,source_height sourceHeight,source_channels sourceChannels,count(*) sessions,
       count(*) FILTER(WHERE mode='DirectPlay') directPlaySessions,count(*) FILTER(WHERE mode='DirectStream') directStreamSessions,
       count(*) FILTER(WHERE mode='Transcode') transcodeSessions,count(*) FILTER(WHERE mode='unknown') unknownSessions,
       count(*) FILTER(WHERE mode='DirectPlay')*1.0/count(*) directPlayFraction
FROM classified GROUP BY client,client_version,device_type,video,audio,audio_index,source_height,source_channels
ORDER BY sessions DESC,client,clientVersion,platform,sourceVideoCodec,selectedAudioCodec,selectedAudioIndex,sourceHeight,sourceChannels
LIMIT $limit OFFSET $offset;
