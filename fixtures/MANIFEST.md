# Fixture list

| File | Expected status | Notes |
| --- | --- | --- |
| minimal-closed.echo | complete | no events |
| seeded-jobqueue.echo | complete | 32 events in 5 event chunks |
| canonical/states.json | n/a | 12 checkpoints |
| truncated-header.echo | incomplete | unverified tail at chunk 1 |
| truncated-payload.echo | incomplete | unverified tail at chunk 1 |
| truncated-checksum.echo | incomplete | unverified tail at chunk 1 |
| truncated-end_marker.echo | incomplete | unverified tail at chunk 1 |
| truncated-file-header.echo | corrupt | short file header |
| missing-terminal.echo | incomplete | terminal record missing |
| trailing-bytes.echo | corrupt | bytes after terminal record |
| bad-checksum.echo | corrupt | bad checksum in chunk 1 |
| bad-checksum-middle.echo | corrupt | bad checksum in a middle chunk |
| unsupported-major.echo | corrupt | major version 2 |
| unknown-required.echo | corrupt | unknown required record |
| unknown-optional.echo | complete | unknown optional records skipped |
| other-producer.echo | complete | generic producer id |
| oversized-chunk.echo | corrupt | chunk length over limit |
| event-spill.echo | corrupt | event runs past its chunk |
| event-count-mismatch.echo | corrupt | event count mismatch |
| backwards-tick.echo | corrupt | tick goes backwards |
| duplicate-ordinal.echo | corrupt | ordinal repeated within tick 0 |
| index/ | n/a | rebuilt chunk indexes |
| replay/ | n/a | clean and diverged transcripts, first mismatch at tick 6 |
