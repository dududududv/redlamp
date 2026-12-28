-- Run only from the temporary plugin copy, with an isolated QATones catalog.
local Tasks = import 'LrTasks'
local Application = import 'LrApplication'
local Export = import 'LrExportSession'
local Path = import 'LrPathUtils'
local File = import 'LrFileUtils'
local Date = import 'LrDate'
local root = Path.parent(_PLUGIN.path)
if not root or not root:match('/build/b096$') then return end
local catalogPath = Path.parent(root)..'/b091/work/QATones/QATones.lrcat'
local batch = File.exists(root..'/batch.enable')
local results = root..(batch and '/batch/lr/' or '/lr/')
local function log(message)
    local out = assert(io.open(results..'events.tsv','a'))
    out:write(string.format('%.6f\t%s\n', Date.currentTime(), tostring(message)))
    out:close()
end
Tasks.startAsyncTask(function()
    local cat = Application.activeCatalog()
    if not cat or cat:getPath() ~= catalogPath then return end
    if File.exists(results..'events.tsv') then return end
    local ok, cause = Tasks.pcall(function()
        log('IMPORT')
        local photos = {}
        for i=0,4 do
            local path = root..'/inputs/QA0'..i..'.ARW'
            assert(File.exists(path), 'missing QA file')
            cat:withWriteAccessDo('RAW benchmark copies', function()
                photos[i] = cat:findPhotoByPath(path) or cat:addPhoto(path)
            end)
            assert(photos[i] and photos[i]:getRawMetadata('path') == path)
        end
        Tasks.sleep(4)
        for i=0,4 do
            local d = photos[i]:getDevelopSettings()
            local values = {i, d.CameraProfile or '-', d.Look and d.Look.Name or '-', d.WhiteBalance or '-'}
            for _,key in ipairs({'Exposure2012','Contrast2012','Highlights2012','Shadows2012','Whites2012',
                                 'Blacks2012','Sharpness','LuminanceSmoothing','ColorNoiseReduction','ProcessVersion'}) do
                values[#values+1] = tostring(d[key])
            end
            log('SETTINGS\t'..table.concat(values,'\t'))
        end
        log('IDLE')
        Tasks.sleep(10)
        for round=1,3 do
            for _,edge in ipairs({2048,0}) do
                local dest = results..round..'-'..edge
                assert(File.exists(dest)=='directory', 'missing output directory '..dest)
                for i=0,4 do
                    assert(not File.exists(dest..'/QA0'..i..'.tif') and cat:getPath()==catalogPath)
                end
                for i=0,(batch and 0 or 4) do
                    local output = dest..'/QA0'..i..'.tif'
                    local settings = {
                        LR_export_destinationType='specificFolder', LR_export_destinationPathPrefix=dest,
                        LR_export_useSubfolder=false, LR_collisionHandling='skip', LR_renamingTokensOn=false,
                        LR_format='TIFF', LR_tiff_bitDepth=16, LR_tiff_compressionMethod='compressionMethod_None',
                        LR_export_colorSpace='sRGB', LR_size_doConstrain=edge>0, LR_size_resizeType='longEdge',
                        LR_size_maxHeight=2048, LR_size_maxWidth=2048, LR_size_units='pixels',
                        LR_outputSharpeningOn=false, LR_reimportExportedPhoto=false,
                    }
                    local key = round..'\t'..edge..'\t'..i
                    log('START\t'..key)
                    local selected = batch and {photos[0],photos[1],photos[2],photos[3],photos[4]} or {photos[i]}
                    local session = Export{photosToExport=selected,exportSettings=settings}
                    if batch then
                        session:doExportOnCurrentTask()
                        for n=0,4 do assert(File.exists(dest..'/QA0'..n..'.tif')) end
                    else
                        local rendered = false
                        for _,rendition in session:renditions{} do
                            local success, path = rendition:waitForRender()
                            assert(success and path==output and File.exists(output),tostring(path))
                            rendered = true
                        end
                        assert(rendered)
                    end
                    log('END\t'..key)
                    Tasks.sleep(0.5)
                end
            end
        end
        log('DRAIN')
        Tasks.sleep(10)
        log('DONE')
    end)
    if not ok then log('ERROR '..tostring(cause)) end
end)
