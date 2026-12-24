# Findings decided against for some workloads but not for all of them, so they
# cannot go in .trivyignore.
#
# Matched on what the finding says rather than left to dismissals: Trivy reports
# line numbers from the rendered chart, and code scanning identifies an alert by
# the template's source at that number. Adding a line anywhere above gives every
# later alert a new identity, and its dismissal stays behind on the old one.
#
# Anything a rule here does not match is reported, including a finding whose
# image line Trivy truncated away.
package trivy

import rego.v1

default ignore := false

# KSV-0125, untrusted registry. Trivy's own setting trusts by the first path
# segment alone, which for ghcr.io would trust every account on it. These are
# exact repositories instead, and the third-party ones must also name a full
# version or a digest. Every image line in the finding has to match, so a script
# that quotes a trusted image cannot vouch for the container's own.
ignore if {
	input.ID == "KSV-0125"
	images := [line.Content |
		some line in input.CauseMetadata.Code.Lines
		regex.match(`^\s*(-\s+)?image:`, line.Content)
	]
	count(images) > 0
	every image in images {
		trusted(image)
	}
}

trusted(line) if {
	regex.match(`^\s*(-\s+)?image:\s*"?ghcr\.io/jdwillmsen/[a-z0-9._-]+[:@]`, line)
}

trusted(line) if {
	regex.match(`^\s*(-\s+)?image:\s*"?(itzg/minecraft-bedrock-server|alpine/k8s)(:[0-9]+\.[0-9]+\.[0-9]+|(:[0-9a-zA-Z._-]+)?@sha256:[0-9a-f]{64})"?\s*$`, line)
}

# The crew units' share-owner init container runs as root with CHOWN alone, to
# hand a new ReadWriteMany volume's root directory to the uid crew runs as.
# Trivy cuts this finding off above the capabilities, so an added one is caught
# by KSV-0106 below, which then stops matching.
ignore if {
	input.ID == "KSV-0022"
	regex.match(`^Container 'share-owner' of Deployment 'crew-[0-9]+' `, input.Message)
}

# These two findings name no container, chart or file, so they are matched on the
# security context itself. Any capability besides CHOWN stops the match, and the
# test fails if a container other than share-owner ever adds CHOWN.
ignore if {
	input.ID == "KSV-0105"
	has_line("runAsUser: 0")
	has_line("allowPrivilegeEscalation: false")
	has_line("readOnlyRootFilesystem: true")
	has_line(`drop: ["ALL"]`)
	has_line(`add: ["CHOWN"]`)
}

ignore if {
	input.ID == "KSV-0106"
	has_line(`drop: ["ALL"]`)
	has_line(`add: ["CHOWN"]`)
}

has_line(text) if {
	some line in input.CauseMetadata.Code.Lines
	trim_space(line.Content) == text
}
