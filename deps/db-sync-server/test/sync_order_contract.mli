include Stm_spec.TEST
  with type t = Logseq_db_sync_server.Sync_order_machine.t
   and type input_event = Logseq_db_sync_server.Sync_order_machine.input_event
   and type output_instruction = Logseq_db_sync_server.Sync_order_machine.output_instruction
   and type transition = Logseq_db_sync_server.Sync_order_machine.transition
   and type config = unit
   and type init_error = unit
