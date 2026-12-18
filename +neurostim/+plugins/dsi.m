classdef dsi < neurostim.plugin
    % Plugin for recording EEG with DSI-Streamer over TCP/IP.
    %
    % DSI-Streamer must have its TCP/IP socket enabled.  These ports follow
    % DSI_report_events: serverOutputPort is the local MATLAB listener
    % (8844), and clientInputPort is the remote DSI endpoint (8944).  The
    % plugin sets the recording filename and starts recording in
    % beforeExperiment, and stops recording in afterExperiment.
    %
    % With DSI on a remote host, port forwarding seems to be necessary.
    % netsh interface portproxy add v4tov4   listenaddress=127.0.0.1   listenport=8844  connectaddress=<MATLAB_IP>  connectport=8844
    % BK - Dec 2026
    properties
        host (1,1) string = "127.0.0.1"
        serverOutputPort (1,1) double = 8844  % Local MATLAB listener; DSI connects here.
        clientInputPort (1,1) double = 8944   % Remote DSI endpoint; MATLAB connects here.
        connectTimeout (1,1) double = 120
        replyTimeout (1,1) double = 10
        fake (1,1) logical   = false
        reportEvents (1,1) logical = false
        warnToggleSocket (1,1) logical = true
        % Optional drive mapping for the computer running DSI-Streamer.
        % For example, ["Z:" "C:"] maps Z: in the Neurostim filename to C: for DSI-Streamer.
        % while "c:\temp" uses that folder on the remote machine
        folder (1,:) string = "";
        triggerSyncCode (1,1) double = 1; % The code on the trigger line that represents the external (photodiode) trigger. Pin 1:4 = Code =[1 2 4 8]
    end

    properties (Constant, Access = private)
        dataPacketType = uint8(1)
        eventPacketType = uint8(5)
    end

    properties (SetAccess = protected)  
        filename (1,1) string = ""
        eventCodes = dictionary(...
                ["GREETING", "DATA_START", "STOP", "MONTAGE", "REFERENCE", ...
                "HEADER", "SETUP", "START"], ...
                uint32([1, 2, 3, 9, 10, 12, 15, 16]));
         
    end

    properties (SetAccess = protected, Transient)
        dataClient = []
        commandListener = []
        commandConnection = []
        commandOutput = []
        packetNumber = uint32(0)
        connectionCancelFigure = []
        connectionCancelRequested (1,1) logical = false
    end

    methods
        function o = dsi(c)
            o = o@neurostim.plugin(c, 'dsi');          
            o.addProperty('isRecording', false);
            o.addProperty('triggerTime', []); % stores the clocktime when the diode was triggered; see recordOnset
        end

        function cleanup(o)
            %CLEANUP Stop recording, if needed, and release DSI sockets.
            % Call this after interrupting an experiment with Ctrl+C.
            o.stopConnectionCancellationListener();
            if o.fake
                return
            end

            try
                if o.isRecording && ~isempty(o.commandOutput)
                    o.sendCommand("STOP", uint8([]));
                    o.waitForReply("STOP");
                end
            catch exception
                warning('DSI:CleanupWarning', 'DSI cleanup warning: %s', exception.message);
            end
            o.closeConnections();
        end

        function delete(o)
            %DELETE Release DSI sockets when the plugin is destroyed.
            o.cleanup();
        end

        function beforeExperiment(o)
            if o.fake
                return
            end

            if o.warnToggleSocket
                uiwait(msgbox({ ...
                    'Toggle Activate TCP/IP Socket off and on in DSI-Streamer.', ...
                    'Click OK after the socket has been toggled.'}, ...
                    'DSI-Streamer TCP/IP Socket', 'help'));
            end

            try
                o.startConnectionCancellationListener();
                streamReady = false;
                for connectionAttempt = 1:2
                    try
                        o.openConnections();
                        o.waitForStreamReady();
                        streamReady = true;
                        break
                    catch exception
                        o.closeConnections();
                        if connectionAttempt == 2
                            rethrow(exception);
                        end
                        o.writeToFeed('DSI startup handshake failed; reconnecting sockets');
                        pause(1);
                    end
                end
                if ~streamReady
                    error('DSI:StreamNotReady', 'DSI-Streamer startup handshake failed.');
                end                
                o.stopConnectionCancellationListener();
                if numel(o.folder)==2
                    % Save to the same directory on a different drive when
                    % the Neurostim drive is not mounted on DSI-Streamer.
                    o.filename = strrep(o.cic.fullFile, o.folder(1), o.folder(2));
                elseif o.folder ~=""
                    % Write to a specific folder on the DSI host                    
                    o.filename = fullfile(o.folder,c.file);
                else
                    o.filename = o.cic.fullFile;
                end
                % DSI assumes a .x is an extension and strips it. Replace
                % with __
                o.filename = strrep(o.filename,'.','__');
                o.sendCommand("SETUP", [uint8(0), writeUint16(numel(unicode2native(o.filename, 'US-ASCII'))), ...
                    unicode2native(o.filename, 'US-ASCII')]);
                o.waitForReply("SETUP");

                o.sendCommand("START", [uint8(0), writeUint32(0)]);
                o.waitForReply("START");
                o.isRecording = true;
                o.writeToFeed(sprintf('Started DSI recording: %s', o.filename));
            catch exception
                o.stopConnectionCancellationListener();
                o.closeConnections();
                rethrow(exception);
            end
        end

        function afterTrial(o)
            % Drain the DSI server-output stream at the end of the trial.
            % EEG data packets are discarded; event packets are reported.
            if o.fake || isempty(o.dataClient)
                return
            end

            eegPacketCount = 0;
            while o.hasPacket()
                data = o.readPacket();
                switch data(6)
                    case o.dataPacketType
                        eegPacketCount = eegPacketCount + 1;
                    case o.eventPacketType
                        if o.reportEvents
                            o.reportEventPacket(data);
                        end
                end
            end
            o.writeToFeed(sprintf('Discarded %u EEG packets after trial.', eegPacketCount));
        end

        function afterExperiment(o)
            if o.fake
                return
            end

            try
                if o.isRecording
                    o.sendCommand("STOP", uint8([]));
                    o.waitForReply("STOP",120); % Wait longer to allow export to complete
                    o.isRecording = false;
                    o.writeToFeed(sprintf('Stopped DSI recording: %s', o.filename));
                end
            catch exception
                o.closeConnections();
                rethrow(exception);
            end
            o.closeConnections();
        end

         function guiSet(o,parms)
            % The nsGui calls this just before the experiment starts and
            % every time the value changes in one of the ui elements. 
            % 
            % o = dsi plugin
            % parms = struct with the current/updated values for each of the elements in the
            % guiLayout, named after the Tag property in the ui.(see
            % guiLayout)
            o.fake              = strcmpi(parms.onOffFakeKnob,'fake');            
            o.reportEvents      = parms.reportEvents;
            o.warnToggleSocket  = parms.warnToggleSocket;
        end
    end

    methods (Static, Access = public)
        function guiLayout(p)
            % Add a checkbox to enable reporting DSI event packets.
            h = uilabel(p);
            h.HorizontalAlignment = 'left';
            h.VerticalAlignment = 'bottom';
            h.Position = [110 39 100 22];
            h.Text = 'Report events';

            h = uicheckbox(p, 'Tag', 'reportEvents');
            h.Position = [150 17 22 22];
            h.Text = '';
            h.Value = false;
            h.Tooltip = 'Report DSI event packets after each trial';

            h = uilabel(p);
            h.HorizontalAlignment = 'left';
            h.VerticalAlignment = 'bottom';
            h.Position = [210 39 120 22];
            h.Text = 'Warn about socket';

            h = uicheckbox(p, 'Tag', 'warnToggleSocket');
            h.Position = [255 17 22 22];
            h.Text = '';
            h.Value = true;
            h.Tooltip = 'Prompt to toggle Activate TCP/IP Socket before connecting';
        end
    end

    methods (Access = protected)
        function openConnections(o)
            % Release handles left by an interrupted or failed run before
            % binding the local client-input listener again.
            if ~isempty(o.commandListener) || ~isempty(o.commandConnection) || ...
                    ~isempty(o.dataClient)
                o.closeConnections();
            end
            
            % Setup a socket to listen for the replies from DSI
            o.writeToFeed(sprintf('Listening for DSI server output on port %d', o.serverOutputPort));
            o.commandListener = javaObject('java.net.ServerSocket', int32(o.serverOutputPort));
            o.commandListener.setSoTimeout(int32(500));
    
            % Connect as a client to the DSI Server
            timer = tic;
            while isempty(o.dataClient) && toc(timer) < o.connectTimeout
                o.checkConnectionCancellation();
                try
                    o.dataClient = tcpclient(o.host, o.clientInputPort, 'Timeout', 0.25);
                catch
                    o.checkConnectionCancellation();
                    pause(0.05);
                end
            end
            o.checkConnectionCancellation();
            if isempty(o.dataClient)
                error('DSI:ConnectionTimeout', ...
                    'Could not connect to DSI-Streamer Client Input at %s:%d.', ...
                    o.host, o.clientInputPort);
            end

            o.writeToFeed('Waiting for DSI-Streamer command connection');
            timer = tic;
            while isempty(o.commandConnection) && toc(timer) < o.connectTimeout
                o.checkConnectionCancellation();
                try
                    o.commandConnection = o.commandListener.accept();
                catch exception
                    if ~contains(exception.message, 'timed out', 'IgnoreCase', true)
                        rethrow(exception);
                    end
                end
                drawnow;
            end
            o.checkConnectionCancellation();
            if isempty(o.commandConnection)
                error('DSI:ConnectionTimeout', ...
                    'DSI-Streamer did not connect to local port %d. (Check port-forwarding on the remote host)', o.serverOutputPort);
            end
            o.commandOutput = o.commandConnection.getOutputStream();
            o.commandListener.close();
            o.commandListener = [];
        end

        function sendCommand(o, eventCode, commandData)
            arguments 
                o (1,1) neurostim.plugins.dsi
                eventCode (1,1) string
                commandData
            end
            payload = [writeUint32(o.eventCodes(eventCode)), writeUint32(1), uint8(commandData)];
            header = [uint8('@ABCD'), uint8(5), writeUint16(numel(payload)), ...
                writeUint32(o.packetNumber)];
            packet = typecast(uint8([header, payload]), 'int8');
            o.commandOutput.write(packet, int32(0), int32(numel(packet)));
            o.commandOutput.flush();
            o.packetNumber = o.packetNumber + 1;
        end

        function waitForStreamReady(o)
            timer = tic;
            while toc(timer) < o.replyTimeout
                if o.hasPacket()
                    data = o.readPacket();
                    if data(6) == o.dataPacketType
                        return
                    elseif data(6) == o.eventPacketType
                        if o.reportEvents
                            o.reportEventPacket(data);
                        end
                        if readUint32(data(13:16)) == o.eventCodes("DATA_START")
                            return
                        end
                    end
                else
                    pause(0.01);
                end
            end
            error('DSI:StreamNotReady', ...
                'DSI-Streamer did not send startup/data packets within %.1f seconds.', ...
                o.replyTimeout);
        end

        function waitForReply(o, expectedCode,timeout)   
            arguments 
                o (1,1) neurostim.plugins.dsi
                expectedCode (1,1) string             
                timeout (1,1) double = o.replyTimeout;
            end
            timer = tic;
            while toc(timer) < timeout
                if o.hasPacket()
                    data = o.readPacket();
                    if data(6) == o.eventPacketType
                        if o.reportEvents
                            o.reportEventPacket(data);
                        end
                    elseif data(6) == 6 && readUint32(data(13:16)) == o.eventCodes(expectedCode)
                        return
                    end
                else
                    pause(0.01);
                end
            end
            error('DSI:ReplyTimeout', ...
                'No DSI confirmation for event code "%s" arrived within %.1f seconds.', ...
                expectedCode, timeout);
        end

        function reportEventPacket(o, data)
            eventCode = readUint32(data(13:16));
            nodeId = readUint32(data(17:20));
            stamp = datestr(now, 'yyyy-mm-dd HH:MM:SS.FFF');

            switch eventCode
                case o.eventCodes("SETUP")
                    recordFormat = data(21);
                    fileNameLength = double(readUint16(data(22:23)));
                    fileName = '';
                    if fileNameLength > 0 && numel(data) >= 23 + fileNameLength
                        fileName = char(data(24:23 + fileNameLength));
                    end
                    message = sprintf('[%s] EVENT SETUP code=%u node=%u recordFormat=%u', ...
                        stamp, eventCode, nodeId, recordFormat);
                    if ~isempty(fileName)
                        message = sprintf('%s filename="%s"', message, fileName);
                    end
                    o.writeToFeed(message);

                case o.eventCodes("START")
                    recordOnTrigger = data(21);
                    timeLimit = readUint32(data(22:25));
                    o.writeToFeed(sprintf('[%s] EVENT START code=%u node=%u recordOnTrigger=%u timeLimit=%u', ...
                        stamp, eventCode, nodeId, recordOnTrigger, timeLimit));

                case o.eventCodes("STOP")
                    o.writeToFeed(sprintf('[%s] EVENT STOP code=%u node=%u', ...
                        stamp, eventCode, nodeId));

                case o.eventCodes("DATA_START")
                    o.writeToFeed(sprintf('[%s] EVENT DATA_START code=%u node=%u', ...
                        stamp, eventCode, nodeId));

                otherwise
                    message = o.parseLengthPrefixedMessage(data, 21);
                    eventName = o.classifyEventCode(eventCode);
                    if isempty(message)
                        o.writeToFeed(sprintf('[%s] EVENT %s code=%u node=%u', ...
                            stamp, eventName, eventCode, nodeId));
                    else
                        o.writeToFeed(sprintf('[%s] EVENT %s code=%u node=%u message="%s"', ...
                            stamp, eventName, eventCode, nodeId, message));
                    end
            end
        end

        function message = parseLengthPrefixedMessage(~, data, offset)
            message = '';
            if numel(data) < offset + 3
                return
            end

            messageLength = double(readUint32(data(offset:offset + 3)));
            messageEnd = offset + 4 + messageLength - 1;
            if messageLength < 1 || numel(data) < messageEnd
                return
            end
            message = char(data(offset + 4:messageEnd));
        end

        function label = classifyEventCode(o, eventCode)
            eventNames = keys(o.eventCodes);
            eventValues = o.eventCodes(eventNames);
            match = eventValues == eventCode;
            if any(match)
                label = char(eventNames(find(match, 1)));
            else
                label = 'OTHER';
            end
        end

        function yes = hasPacket(o)
            yes = ~isempty(o.dataClient) && o.dataClient.NumBytesAvailable >= 12;
        end

        function data = readPacket(o)
            header = uint8(read(o.dataClient, 12, 'uint8'));
            payloadLength = double(readUint16(header(7:8)));
            payload = uint8([]);
            if payloadLength > 0
                while o.dataClient.NumBytesAvailable < payloadLength
                    pause(0.001);
                end
                payload = uint8(read(o.dataClient, payloadLength, 'uint8'));
            end
            data = [header, payload];
        end

        function closeConnections(o)
            if ~isempty(o.commandConnection)
                try o.commandConnection.close(); catch, end
            end
            if ~isempty(o.commandListener)
                try o.commandListener.close(); catch, end
            end
            if ~isempty(o.dataClient)
                try delete(o.dataClient); catch, end
            end
            o.commandConnection = [];
            o.commandListener = [];
            o.commandOutput = [];
            o.dataClient = [];
            o.isRecording = false;
        end

        function startConnectionCancellationListener(o)
            o.connectionCancelRequested = false;
            try
                o.connectionCancelFigure = figure( ...
                    'Name', 'DSI connection', ...
                    'NumberTitle', 'off', ...
                    'MenuBar', 'none', ...
                    'ToolBar', 'none', ...
                    'HandleVisibility', 'callback', ...
                    'Position', [100 100 360 80], ...
                    'WindowKeyPressFcn', @o.connectionKeyPress, ...
                    'CloseRequestFcn', @o.cancelConnection);
                uicontrol(o.connectionCancelFigure, ...
                    'Style', 'text', ...
                    'Units', 'normalized', ...
                    'Position', [0 0 1 1], ...
                    'String', 'Connecting to DSI-Streamer... Press Esc to cancel.', ...
                    'FontSize', 11);
                figure(o.connectionCancelFigure);
                drawnow;
            catch exception
                o.connectionCancelFigure = [];
                warning('DSI:CancelListenerWarning', ...
                    'Could not create the DSI connection cancel window: %s', exception.message);
            end
        end

        function stopConnectionCancellationListener(o)
            if ~isempty(o.connectionCancelFigure) && isgraphics(o.connectionCancelFigure)
                delete(o.connectionCancelFigure);
            end
            o.connectionCancelFigure = [];
        end

        function connectionKeyPress(o, ~, event)
            if strcmpi(event.Key, 'escape')
                o.connectionCancelRequested = true;
            end
        end

        function cancelConnection(o, src, ~)
            o.connectionCancelRequested = true;
            delete(src);
            o.connectionCancelFigure = [];
        end

        function checkConnectionCancellation(o)
            drawnow;
            if o.connectionCancelRequested
                error('DSI:ConnectionCancelled', ...
                    'DSI-Streamer connection attempt cancelled by the user.');
            end
        end
    end

    methods (Static)
         function logOnset(s,startTime)
            % This function sets the time to indicate that a stimulus 
            % just appeared on the screen (i.e. first frame flip)
            % I use a static function to make the notation easier for the
            % user, but by using CIC I nevertheless make use of the dsi
            % object that is currently loaded.
            % INPUT
            % s =  stimulus
            % startTime = flipTime in clocktime (i.e. not relative to the
            % trial)
            % EXAMPLE
            % addDiodeFlasher(test,'onColor',250,'offColor',0,'size',0.02,'location','ne') ;
            %  c.dsi.triggerCode = 1; %Diode is connected to pin 1
            % test.onsetFunction  =@neurostim.plugins.dsi.logOnset;    
            % Whenever the test stimulus turn on, it flashes the diode and
            % calls this funciton, whcih sets the clocktime of the flash.
            s.cic.dsi.triggerTime = startTime;
        end
    end
end

function bytes = writeUint16(value)
bytes = typecast(swapbytes(uint16(value)), 'uint8');
end

function bytes = writeUint32(value)
bytes = typecast(swapbytes(uint32(value)), 'uint8');
end

function value = readUint16(bytes)
value = typecast(fliplr(uint8(bytes)), 'uint16');
end

function value = readUint32(bytes)
value = typecast(fliplr(uint8(bytes)), 'uint32');
end
