# Mailcatcher

Developers and their agents use Mailcatcher to inspect email sent by development servers.

## Language

**Workstation**:
A Mac or Linux machine where a development server sends test mail. A workstation can run without a display.
_Avoid_: Device, node

**Fleet**:
The workstations a developer uses together.
_Avoid_: Cluster

**Project**:
The application under development. Mail for one project can come from several workstations.
_Avoid_: Machine, repository

**Inbox**:
The developer's view of captured messages across the fleet. Choosing a project narrows the inbox to mail for that project.
_Avoid_: Server inbox

**Listener**:
The part of Mailcatcher that receives test mail on a workstation. It can run without a desktop.
_Avoid_: Agent

**Relay**:
The part of Mailcatcher that holds recent encrypted mail for paired devices, including while the originating workstation is offline.
_Avoid_: Listener

**Paired device**:
A Mac or phone approved to read the fleet's mail.
_Avoid_: Listener

**Captured message**:
One email a development server handed to Mailcatcher for inspection. Two sends count as two messages, even if their contents match.
_Avoid_: Outgoing mail, conversation

**Agent**:
A coding or testing assistant that checks what a development server sent.
_Avoid_: Workstation, listener

**Run**:
One test attempt within a project. Its agent can read the messages addressed to that run. The developer can see them alongside ordinary project mail.
_Avoid_: Inbox, session

**Finding**:
An issue that Mailcatcher identified in one captured message. A finding includes the affected part and a suggested fix.
_Avoid_: Failed test

**Fix request**:
A note that points an agent at one part of a captured email and says what to change. It keeps the part, a picture and the facts about the email after the email expires.
_Avoid_: Ticket, feedback, comment

**Test assertion**:
A condition an agent or developer explicitly asks Mailcatcher to check, such as whether a receipt contains the expected amount.
_Avoid_: Delivery confirmation

**Tag**:
A label on a captured message, such as `checkout` or `variant-a`. Several messages can share a tag, and one message can have several tags.
_Avoid_: Run ID

**Experiment**:
A named comparison of versions of an email within a project. A test run can include multiple experiments.
_Avoid_: Test run

**Variant**:
One version of a message in an experiment. A variant tag identifies which version the test expects.
_Avoid_: Winner
