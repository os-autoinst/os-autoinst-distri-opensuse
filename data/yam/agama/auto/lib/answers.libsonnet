{
    questions_decrypt(decrypt_password='', deprecated_properties=true)::
    if deprecated_properties then {
        class: "storage.luks_activation",
        answer: "decrypt",
        password: decrypt_password,
    } else {
        class: "luksActivation",
        action: "decrypt",
        value: decrypt_password,
    },
    questions_import_gpg(deprecated_properties=true)::
    if deprecated_properties then {
        class: "software.import_gpg",
        answer: "Trust",
    } else {
        class: "importGpg",
        action: "Trust",
    },
    questions_activate_multipath(deprecated_properties=true)::
    if deprecated_properties then {
        class: "storage.activate_multipath",
        answer: "yes",
    } else {
        class: "multipathActivation",
        action: "yes",
    },
}
