#!/usr/bin/env -S nu --no-config-file --stdin
# Stands in for claude in the process tests.

def --wrapped main [...args] {
    print -e "fake claude stderr"

    mut turn = 0
    for line in (open --raw /dev/stdin | lines) {
        if ($line | from json).type == "control_request" {
            print '{"type":"control_response","response":{"subtype":"success","request_id":"req_1"}}'

            # Leaves a process behind that holds stderr open.
            if $env.FAKE_MODE? == "orphan" {
                ^sh -c "sleep 5 >/dev/null &"
                return
            }
            continue
        }

        $turn += 1
        let current = $turn
        let padding = "" | fill --width 200 --character x
        # All in one write, so one read holds many lines.
        let messages = 0..<20 | each {|i|
            {type: assistant, message: {content: [{type: text, text: $"turn($current)-msg($i)-($padding)"}]}} | to json --raw
        }
        print ($messages | append '{"type":"result","subtype":"success","result":"ok"}' | str join "\n")
    }
}
