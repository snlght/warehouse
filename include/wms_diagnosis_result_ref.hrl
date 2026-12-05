-ifndef(WMS_DIAGNOSIS_RESULT_REF_HRL).
-define(WMS_DIAGNOSIS_RESULT_REF_HRL, "wms_diagnosis_result_ref_hrl").

-record(wms_diagnosis_result_ref, {
    id = <<>>,
    next = [],
    prev = [],
    cn = <<>>,
    service_order = <<>>,
    diagnosis_result = <<>>
}).

-endif.
