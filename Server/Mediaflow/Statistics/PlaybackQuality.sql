SELECT s.client,d.client_version clientVersion,s.device_type platform,e.method,
       e.video sourceVideoCodec,e.audio selectedAudioCodec,e.audio_index selectedAudioIndex,
       d.source_width sourceWidth,d.source_height sourceHeight,d.source_channels sourceChannels,
       d.output_video outputVideoCodec,d.output_audio outputAudioCodec,d.output_width outputWidth,
       d.output_height outputHeight,d.output_channels outputChannels,e.transcode_reasons transcodeReasons,
       count(DISTINCT s.root) sessions,count(*) reports
FROM mf_pa_sessions s JOIN mf_events e ON e.session=s.id LEFT JOIN mf_playback_details d ON d.event=e.id
WHERE e.id NOT IN mf_history_conflicts AND e.kind IN ('start','progress') AND ((e.stamp >= $from AND e.stamp < $until)
     OR EXISTS(SELECT 1 FROM mf_pa_active a WHERE a.event=e.id))
GROUP BY 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16
ORDER BY sessions DESC,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16
LIMIT $limit OFFSET $offset;
